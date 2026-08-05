// SPDX-License-Identifier: LGPL-3.0-or-later
import FLACModel
import FLACPrimitives

/// Reads FLAC subframes (RFC 9639 §9.2, §32): the header, the wasted-bits
/// count, the type body, and the coded residual.
public enum SubframeReader {

    /// Reads one subframe at the given bit depth (`subframeBitDepth` already
    /// includes the +1 for a side channel). Returns the parsed subframe with
    /// the wasted-bit count recorded but NOT applied — the caller shifts the
    /// reconstructed samples left by `wastedBits` before undoing channel
    /// decorrelation (RFC 9639 §9.2.2).
    public static func read<Source: ByteSource>(
        blockSize: Int,
        subframeBitDepth: Int,
        from r: inout BitReader<Source>
    ) throws -> Subframe {
        guard try r.readBit() == 0 else {
            throw FLACError.invalidSubframe("mandatory zero bit not 0")
        }
        let type = Int(try r.readBits(6))

        // Wasted bits (RFC 9639 §9.2.2): unary-coded count minus one.
        var wastedBits = 0
        if try r.readBit() == 1 {
            let unary = try r.readUnary()
            wastedBits = Int(unary) + 1
            guard wastedBits < subframeBitDepth else {
                throw FLACError.invalidSubframe(
                    "wasted bits \(wastedBits) >= subframe bit depth \(subframeBitDepth)"
                )
            }
        }
        let depth = subframeBitDepth - wastedBits

        switch type {
        case 0b000000: // Constant
            let value = try r.readSigned(depth)
            return .constant(value, wastedBits: wastedBits)

        case 0b000001: // Verbatim
            var samples = [Int64]()
            samples.reserveCapacity(blockSize)
            for _ in 0..<blockSize {
                samples.append(try r.readSigned(depth))
            }
            return .verbatim(samples, wastedBits: wastedBits)

        case 0b001000...0b001100: // Fixed predictor, order = type − 8
            let order = type - 0b001000
            let warmup = try readWarmup(order: order, depth: depth, from: &r)
            let residual = try readResidual(blockSize: blockSize, predictorOrder: order, from: &r)
            return .fixed(order: order, warmup: warmup, residual: residual, wastedBits: wastedBits)

        case 0b100000...0b111111: // Linear predictor, order = type − 31
            let order = type - 0b100000 + 1
            let warmup = try readWarmup(order: order, depth: depth, from: &r)
            let precisionField = try r.readBits(4)
            guard precisionField != 0b1111 else {
                throw FLACError.forbiddenPattern("qlp precision 0b1111")
            }
            let precision = Int(precisionField) + 1
            let shift = try r.readSigned(5)
            guard shift >= 0 else {
                throw FLACError.forbiddenPattern("negative shift")
            }
            var coeffs = [Int32]()
            coeffs.reserveCapacity(order)
            for _ in 0..<order {
                coeffs.append(Int32(truncatingIfNeeded: try r.readSigned(precision)))
            }
            let residual = try readResidual(blockSize: blockSize, predictorOrder: order, from: &r)
            return .lpc(
                order: order,
                warmup: warmup,
                precision: precision,
                shift: Int(shift),
                coeffs: coeffs,
                residual: residual,
                wastedBits: wastedBits
            )

        default:
            throw FLACError.invalidSubframe("reserved subframe type \(type)")
        }
    }

    private static func readWarmup<Source: ByteSource>(
        order: Int,
        depth: Int,
        from r: inout BitReader<Source>
    ) throws -> [Int64] {
        var warmup = [Int64]()
        warmup.reserveCapacity(order)
        for _ in 0..<order {
            warmup.append(try r.readSigned(depth))
        }
        return warmup
    }

    /// Reads a coded residual (RFC 9639 §9.2.7, §32.3): the coding method, the
    /// partition order, and one Rice-coded (or escaped) partition per `2^p`.
    ///
    /// The first partition holds `(blockSize >> p) − predictorOrder` samples;
    /// every other partition holds `blockSize >> p`. Escaped partitions store
    /// raw `s(b)` samples, where `b == 0` means an all-zero partition that
    /// stores nothing.
    public static func readResidual<Source: ByteSource>(
        blockSize: Int,
        predictorOrder: Int,
        from r: inout BitReader<Source>
    ) throws -> [Int32] {
        let method = try r.readBits(2)
        guard method < 2 else {
            throw FLACError.reservedValue(field: "residual method", value: Int(method))
        }
        let paramBits = method == 0 ? 4 : 5
        let escape = method == 0 ? UInt64(0b1111) : UInt64(0b11111)
        let partitionOrder = Int(try r.readBits(4))
        let partitions = 1 << partitionOrder

        guard blockSize % partitions == 0 else {
            throw FLACError.invalidSubframe("block size \(blockSize) not divisible by \(partitions)")
        }
        let perPartition = blockSize >> partitionOrder
        guard perPartition > predictorOrder else {
            throw FLACError.invalidSubframe("partition size \(perPartition) <= predictor order \(predictorOrder)")
        }

        var residual = [Int32]()
        residual.reserveCapacity(blockSize - predictorOrder)
        for i in 0..<partitions {
            let count = (i == 0) ? perPartition - predictorOrder : perPartition
            let param = try r.readBits(paramBits)
            if param == escape {
                let bits = Int(try r.readBits(5)) // per-sample width, 0...31
                if bits == 0 {
                    residual.append(contentsOf: repeatElement(0, count: count))
                } else {
                    for _ in 0..<count {
                        residual.append(Int32(truncatingIfNeeded: try r.readSigned(bits)))
                    }
                }
            } else {
                let m = Int(param)
                for _ in 0..<count {
                    let q = try r.readUnary()
                    let tail = m > 0 ? try r.readBits(m) : 0
                    // A corrupt stream can make q arbitrarily large; wrap
                    // rather than trap (spec §22.5). The reconstructed sample
                    // is range-checked later against the frame's bit depth.
                    let folded = UInt32(truncatingIfNeeded: (q &<< UInt64(m)) | tail)
                    residual.append(unzigzag(folded))
                }
            }
        }
        return residual
    }
}
