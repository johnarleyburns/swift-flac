// SPDX-License-Identifier: LGPL-3.0-or-later
import FLACModel
import FLACPrimitives

/// Subframe encoding and predictor selection (spec §33): wasted bits, the
/// constant test, the fixed predictors 0–4, the LPC predictors with the full
/// §34 pipeline, Rice-partition-coded residuals, and the VERBATIM fallback.
///
/// Candidates are written into a scratch `BitWriter` so their exact bit costs
/// feed the interchannel-decorrelation decision (§36.2); the winner is then
/// written into the frame's writer.
enum SubframeEncoder {

    /// A costed subframe: the winning predictor and the data needed to write
    /// it. Built once per channel and written by `write(_:into:)` so the
    /// interchannel-decorrelation decision (§36.2) costs each channel exactly
    /// once — the LPC pipeline is the encoder's hot path and is never run
    /// twice for the same subblock.
    struct Block: Sendable {
        enum Kind: Sendable {
            case constant(value: Int32, wasted: Int)
            case verbatim(samples: [Int32], wasted: Int)
            case fixed(order: Int, warmup: [Int32], residual: [Int32], wasted: Int, plan: RicePartitionOptimizer.Plan)
            case lpc(order: Int, warmup: [Int32], precision: Int, shift: Int, coeffs: [Int32], residual: [Int32], wasted: Int, plan: RicePartitionOptimizer.Plan)
        }
        var kind: Kind
        var depth: Int
        var totalBits: Int
    }

    /// Costs `samples` (length `blockSize`, at `bitDepth` bits per sample,
    /// side channels already at depth+1) and returns the cheapest valid
    /// subframe (spec §33). Throws `.inputOutOfRange` if a sample does not
    /// fit the declared bit depth.
    static func costBlock(
        samples: [Int32],
        bitDepth: Int,
        blockSize: Int,
        options: ResolvedEncodeOptions
    ) throws -> Block {
        return try cost(samples: samples, bitDepth: bitDepth,
                        blockSize: blockSize, options: options)
    }

    /// Encodes `samples` (length `blockSize`, at `bitDepth` bits per sample,
    /// side channels already at depth+1) into `w`, returning the exact number
    /// of bits written. Throws `.inputOutOfRange` if a sample does not fit
    /// the declared bit depth.
    static func encode(
        samples: [Int32],
        bitDepth: Int,
        blockSize: Int,
        options: ResolvedEncodeOptions,
        into w: inout BitWriter
    ) throws -> Int {
        let block = try costBlock(samples: samples, bitDepth: bitDepth,
                                  blockSize: blockSize, options: options)
        write(block, into: &w)
        return block.totalBits
    }

    /// Writes a block produced by `costBlock` into `w`.
    static func write(_ block: Block, into w: inout BitWriter) {
        w.writeBit(0)
        switch block.kind {
        case .constant(let value, let wasted):
            w.writeBits(0b000000, 6)
            writeWastedFlag(k: wasted, into: &w)
            w.writeSigned(Int64(value), block.depth)

        case .verbatim(let samples, let wasted):
            w.writeBits(0b000001, 6)
            writeWastedFlag(k: wasted, into: &w)
            for sample in samples {
                w.writeSigned(Int64(sample) >> Int64(wasted), block.depth)
            }

        case .fixed(let order, let warmup, let residual, let wasted, let plan):
            w.writeBits(UInt64(0b001000 + order), 6)
            writeWastedFlag(k: wasted, into: &w)
            for value in warmup {
                w.writeSigned(Int64(value), block.depth)
            }
            writeResidual(residual: residual, plan: plan, into: &w)

        case .lpc(let order, let warmup, let precision, let shift, let coeffs, let residual, let wasted, let plan):
            w.writeBits(UInt64(0b100000 + order - 1), 6)
            writeWastedFlag(k: wasted, into: &w)
            for value in warmup {
                w.writeSigned(Int64(value), block.depth)
            }
            w.writeBits(UInt64(precision - 1), 4)
            w.writeBits(UInt64(shift), 5)
            for coefficient in coeffs {
                w.writeSigned(Int64(coefficient), precision)
            }
            writeResidual(residual: residual, plan: plan, into: &w)
        }
    }

    // MARK: - Costing

    /// Costs every candidate and returns the cheapest (`constant`, `fixed`
    /// 0–4, `lpc` 1–maxLPCOrder, or `verbatim`) with its exact bit count
    /// (spec §33, §34).
    private static func cost(
        samples: [Int32],
        bitDepth: Int,
        blockSize: Int,
        options: ResolvedEncodeOptions
    ) throws -> Block {
        guard samples.count == blockSize else {
            throw FLACError.unsupported("subframe sample count \(samples.count) != block size \(blockSize)")
        }
        // Sample range guard: values must fit the declared bit depth
        // (spec §26: `.inputOutOfRange`).
        let maxValue: Int64 = 1 << Int64(bitDepth - 1)
        for sample in samples {
            let v = Int64(sample)
            guard v >= -maxValue && v <= maxValue - 1 else {
                throw FLACError.inputOutOfRange(
                    "sample \(sample) outside \(bitDepth)-bit range"
                )
            }
        }

        // Wasted bits (spec §33.1): the common trailing zero bit count.
        var orAll: Int32 = 0
        for sample in samples { orAll |= sample }
        let wasted = orAll == 0 ? 0 : min(orAll.trailingZeroBitCount, bitDepth - 1)
        let depth = bitDepth - wasted
        let shifted = wasted > 0 ? samples.map { $0 >> Int32(wasted) } : samples

        let headerBits = 7 + (wasted > 0 ? wasted : 0) // zero bit + 6 type bits + wasted unary k−1

        // Constant test.
        let isConstant = shifted.allSatisfy { $0 == shifted[0] }
        if isConstant {
            return Block(
                kind: .constant(value: shifted[0], wasted: wasted),
                depth: depth,
                totalBits: headerBits + depth
            )
        }

        // Fixed predictors 0–4 (spec §33.2): residual of order o = the o-th
        // difference of x, taken from index o; |r| < 2^31 is required, else
        // the order is disqualified (§15.3). At lower presets the orders are
        // preselected by the `Σ|residual|` estimate and only the best few are
        // costed exactly; higher presets evaluate all five.
        var candidates: [(order: Int, residual: [Int32], estimate: Int64)] = []
        var levels: [[Int64]] = [shifted.map(Int64.init)]
        for o in 0...4 {
            if o > 0 {
                let previous = levels[o - 1]
                var next = [Int64](repeating: 0, count: previous.count)
                for n in 1..<previous.count {
                    next[n] = previous[n] - previous[n - 1]
                }
                levels.append(next)
            }
            let residuals = levels[o]
            var fits = true
            var estimate: Int64 = 0
            for r in residuals[o...] {
                if r >= 1 << 31 || r < -(1 << 31) {
                    fits = false
                    break
                }
                estimate += Swift.abs(r)
            }
            guard fits else { continue }
            candidates.append((
                order: o,
                residual: residuals[o...].map { Int32(truncatingIfNeeded: $0) },
                estimate: estimate
            ))
        }
        candidates.sort { $0.estimate < $1.estimate }

        var best: Block? = nil
        for candidate in candidates.prefix(options.exactFixedOrderCount) {
            let o = candidate.order
            let plan = RicePartitionOptimizer.bestPlan(
                residual: candidate.residual,
                blockSize: blockSize,
                predictorOrder: o,
                maxPartitionOrder: options.maxRicePartitionOrder,
                use5BitParameters: options.use5BitRiceParameters
            )
            let bits = headerBits + o * depth + plan.totalBits
            if best == nil || bits < best!.totalBits {
                best = Block(
                    kind: .fixed(
                        order: o,
                        warmup: Array(shifted[..<o]),
                        residual: candidate.residual,
                        wasted: wasted,
                        plan: plan
                    ),
                    depth: depth,
                    totalBits: bits
                )
            }
        }

        // LPC candidates (spec §34): the pipeline of §34.2–§34.6 produces
        // quantized predictors whose residuals are costed exactly here; the
        // cheapest (window, order, precision) combination competes with the
        // fixed predictors. Every residual is already range-guarded (§15.3).
        if options.maxLPCOrder > 0 {
            for candidate in LPCPredictor.candidates(
                samples: shifted,
                depth: depth,
                blockSize: blockSize,
                maxOrder: options.maxLPCOrder,
                windows: options.apodizations,
                qlpCoeffPrecision: options.qlpCoeffPrecision,
                exhaustivePrecisionSearch: options.exhaustivePrecisionSearch,
                exhaustiveModelSearch: options.exhaustiveModelSearch,
                exactOrderCount: options.exactLPCOrderCount
            ) {
                let plan = RicePartitionOptimizer.bestPlan(
                    residual: candidate.residual,
                    blockSize: blockSize,
                    predictorOrder: candidate.order,
                    maxPartitionOrder: options.maxRicePartitionOrder,
                    use5BitParameters: options.use5BitRiceParameters
                )
                let bits = headerBits + candidate.order * depth + 4 + 5
                    + candidate.order * candidate.precision + plan.totalBits
                if best == nil || bits < best!.totalBits {
                    best = Block(
                        kind: .lpc(
                            order: candidate.order,
                            warmup: Array(shifted[..<candidate.order]),
                            precision: candidate.precision,
                            shift: candidate.shift,
                            coeffs: candidate.coeffs,
                            residual: candidate.residual,
                            wasted: wasted,
                            plan: plan
                        ),
                        depth: depth,
                        totalBits: bits
                    )
                }
            }
        }

        // VERBATIM fallback.
        let verbatimBits = headerBits + blockSize * depth
        if best == nil || verbatimBits < best!.totalBits {
            best = Block(kind: .verbatim(samples: samples, wasted: wasted), depth: depth,
                         totalBits: verbatimBits)
        }
        return best!
    }

    // MARK: - Writing

    private static func writeWastedFlag(k: Int, into w: inout BitWriter) {
        if k > 0 {
            w.writeBit(1)
            w.writeUnary(UInt64(k - 1)) // k−1 zeros then a 1
        } else {
            w.writeBit(0)
        }
    }

    private static func writeResidual(
        residual: [Int32],
        plan: RicePartitionOptimizer.Plan,
        into w: inout BitWriter
    ) {
        w.writeBits(UInt64(plan.method), 2)
        w.writeBits(UInt64(plan.partitionOrder), 4)
        var index = 0
        for partition in plan.partitions {
            let paramBits = plan.method == 0 ? 4 : 5
            if partition.parameter < 0 {
                // Escape: write the all-ones parameter, then b, then raw
                // two's-complement samples (b = 0 stores nothing).
                w.writeBits(UInt64((1 << paramBits) - 1), paramBits)
                w.writeBits(UInt64(partition.escapeBits), 5)
                if partition.escapeBits > 0 {
                    for _ in 0..<partition.count {
                        let value = residual[index]
                        w.writeSigned(Int64(value), partition.escapeBits)
                        index += 1
                    }
                } else {
                    index += partition.count
                }
            } else {
                w.writeBits(UInt64(partition.parameter), paramBits)
                for _ in 0..<partition.count {
                    let value = residual[index]
                    let folded = zigzag(value)
                    let q = folded >> UInt32(partition.parameter)
                    let tail = folded & ((1 << UInt32(partition.parameter)) - 1)
                    w.writeUnary(UInt64(q))
                    if partition.parameter > 0 {
                        w.writeBits(UInt64(tail), partition.parameter)
                    }
                    index += 1
                }
            }
        }
    }
}
