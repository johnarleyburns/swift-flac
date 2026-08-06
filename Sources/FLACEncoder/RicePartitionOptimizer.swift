// SPDX-License-Identifier: LGPL-3.0-or-later
import FLACPrimitives

/// Rice partition optimization (spec §35): for a residual, choose the
/// partition order `p` (0...maxRicePartitionOrder) and, per partition, the
/// Rice parameter (or an escape) minimizing the exact coded bit count.
///
/// The search is exact but cheap: per-partition folded-value bit histograms
/// are built once at the finest partition order and merged pairwise up the
/// tree (§35.2), so every partition order is costed in one sweep, and the
/// cost at parameter `m` follows from the histogram in O(1) — the exact
/// `Σ(zigzag(r) >> m)` equals `Σ_b C[b]·2^(b−m)` over set bits `b`.
enum RicePartitionOptimizer {

    /// One partition's coding decision.
    struct Partition: Sendable {
        /// The number of residuals in this partition.
        var count: Int
        /// The Rice parameter `m`, or `-1` when the partition is escaped.
        var parameter: Int
        /// When escaped: the per-sample two's-complement width `b` (0 means
        /// an all-zero partition, which stores nothing).
        var escapeBits: Int
    }

    /// A complete residual coding plan.
    struct Plan: Sendable {
        /// 0 = 4-bit parameters (escape `0b1111`), 1 = 5-bit (escape `0b11111`).
        var method: Int
        var partitionOrder: Int
        var partitions: [Partition]
        /// The exact total coded bits: method(2) + order(4) + per-partition
        /// parameter headers + payload.
        var totalBits: Int
        /// Whether any partition's best 4-bit parameter hit the `m = 14` cap
        /// (the signal for "5-bit parameters may be cheaper").
        var usesSaturatedParameter: Bool
    }

    /// The best plan for `residual` (length `blockSize − predictorOrder`).
    /// The first partition carries `perPartition − predictorOrder` samples;
    /// every other partition carries `perPartition`.
    ///
    /// The 5-bit parameter method can only beat 4-bit when the residuals are
    /// large enough that the 4-bit optimum saturates at the `m = 14` cap, so
    /// it is only evaluated then (spec §35.2).
    static func bestPlan(
        residual: [Int32],
        blockSize: Int,
        predictorOrder: Int,
        maxPartitionOrder: Int,
        use5BitParameters: Bool
    ) -> Plan {
        let fourBit = bestPlan(residual: residual, blockSize: blockSize,
                               predictorOrder: predictorOrder,
                               maxPartitionOrder: maxPartitionOrder, paramBits: 4)
        if use5BitParameters, fourBit.usesSaturatedParameter {
            let fiveBit = bestPlan(residual: residual, blockSize: blockSize,
                                   predictorOrder: predictorOrder,
                                   maxPartitionOrder: maxPartitionOrder, paramBits: 5)
            if fiveBit.totalBits < fourBit.totalBits { return fiveBit }
        }
        return fourBit
    }

    /// A folded-value bit histogram: `C[b]` = how many residuals have bit `b`
    /// set in their zigzag encoding, plus the maximum two's-complement width
    /// needed to write a residual raw (0 for an all-zero partition).
    private struct Stats {
        var counts: [UInt32]
        var maxWidth: Int
    }

    private static func bestPlan(
        residual: [Int32],
        blockSize: Int,
        predictorOrder: Int,
        maxPartitionOrder: Int,
        paramBits: Int
    ) -> Plan {
        // Largest partition order satisfying the format's divisibility and
        // first-partition-count constraints (§15, §35.3).
        var maxP = 0
        while maxP < maxPartitionOrder,
              blockSize % (1 << (maxP + 1)) == 0,
              (blockSize >> (maxP + 1)) > predictorOrder {
            maxP += 1
        }

        // Build per-partition stats at the finest order in one pass (§35.2).
        let partitions = 1 << maxP
        let perPartition = blockSize >> maxP
        var stats: [Stats] = []
        stats.reserveCapacity(partitions)
        var index = 0
        for i in 0..<partitions {
            let count = (i == 0) ? perPartition - predictorOrder : perPartition
            var counts = [UInt32](repeating: 0, count: 32)
            var maxWidth = 0
            for _ in 0..<count {
                let folded = zigzag(residual[index])
                index += 1
                // The folded value's bit width equals the two's-complement
                // width of the signed residual, so one pass covers both the
                // histogram and the escape width.
                let width = 32 - folded.leadingZeroBitCount
                if width > maxWidth { maxWidth = width }
                addToHistogram(folded, into: &counts)
            }
            stats.append(Stats(counts: counts, maxWidth: maxWidth))
        }

        // Cost every partition order from the finest down, merging stats
        // pairwise as we go, and keep the cheapest (§35.2).
        var best: Plan? = nil
        var levelStats = stats
        for level in stride(from: maxP, through: 0, by: -1) {
            let levelPartitions = 1 << level
            let levelPer = blockSize >> level
            var total = 2 + 4 // method(2) + partition order(4)
            var parts: [Partition] = []
            parts.reserveCapacity(levelPartitions)
            for i in 0..<levelPartitions {
                let count = (i == 0) ? levelPer - predictorOrder : levelPer
                let (m, width, riceCost, escapeCost) = bestPartitionCost(
                    stats: levelStats[i], count: count, paramBits: paramBits
                )
                if escapeCost < riceCost {
                    total += escapeCost
                    parts.append(Partition(count: count, parameter: -1, escapeBits: width))
                } else {
                    total += riceCost
                    parts.append(Partition(count: count, parameter: m, escapeBits: 0))
                }
            }
            let saturated = parts.contains { $0.parameter == (1 << paramBits) - 2 }
            let plan = Plan(method: paramBits == 4 ? 0 : 1, partitionOrder: level,
                            partitions: parts, totalBits: total,
                            usesSaturatedParameter: saturated)
            if best == nil || plan.totalBits < best!.totalBits {
                best = plan
            }
            if level > 0 {
                var merged: [Stats] = []
                merged.reserveCapacity(levelPartitions / 2)
                for i in stride(from: 0, to: levelPartitions, by: 2) {
                    let a = levelStats[i]
                    let b = levelStats[i + 1]
                    var counts = [UInt32](repeating: 0, count: 32)
                    for bit in 0..<32 {
                        counts[bit] = a.counts[bit] &+ b.counts[bit]
                    }
                    merged.append(Stats(
                        counts: counts,
                        maxWidth: Swift.max(a.maxWidth, b.maxWidth)
                    ))
                }
                levelStats = merged
            }
        }
        return best!
    }

    /// Cost of the best (m, or escape) for one partition, including the
    /// `paramBits` header bits the parameter itself costs (spec §35.1).
    private static func bestPartitionCost(
        stats: Stats, count: Int, paramBits: Int
    ) -> (parameter: Int, escapeBits: Int, riceCost: Int, escapeCost: Int) {
        guard count > 0 else { return (0, 0, 0, 0) }

        // Suffix sums over the histogram: suffix[m] = Σ_{b≥m} C[b]·2^b, so
        // Σ(zigzag(r) >> m) = suffix[m] >> m — exact, O(1) per m.
        var suffix = [UInt64](repeating: 0, count: 33)
        var acc: UInt64 = 0
        for bit in stride(from: 31, through: 0, by: -1) {
            acc &+= UInt64(stats.counts[bit]) << UInt64(bit)
            suffix[bit] = acc
        }

        let maxM = (1 << paramBits) - 2 // all-ones is the escape
        var bestM = 0
        var bestCost = Int.max
        for m in 0...maxM {
            // The parameter field costs `paramBits` once per partition; each
            // sample then costs its unary quotient + terminating bit + the
            // m-bit remainder (spec §35.1).
            let cost = paramBits + count * (1 + m) + Int(suffix[m] >> UInt64(m))
            if cost < bestCost { bestCost = cost; bestM = m }
        }

        // Escape cost (spec §35.2): paramBits + 5 + count·b, where b is the
        // per-sample two's-complement width. Widths beyond 31 bits cannot be
        // stored in the 5-bit `b` field, so escape is infeasible for them.
        let escapeCost = stats.maxWidth > 31 ? Int.max : paramBits + 5 + count * stats.maxWidth
        return (bestM, stats.maxWidth, bestCost, escapeCost)
    }

    /// The number of bits needed to write `r` as a signed two's-complement
    /// value (0 for zero). Equal to the folded value's bit width.
    static func twosComplementWidth(_ r: Int32) -> Int {
        if r == 0 { return 0 }
        return 32 - zigzag(r).leadingZeroBitCount
    }

    // MARK: - Bit histogram

    /// For every byte, a bitmask of its set-bit positions (bit `b` of the
    /// mask = position `b` is set), for table-driven histogramming.
    private static let byteBitMasks: [UInt8] = {
        (0..<256).map { value in
            var mask: UInt8 = 0
            var v = value
            while v > 0 {
                let bit = v.trailingZeroBitCount
                mask |= UInt8(1 << bit)
                v &= v - 1
            }
            return mask
        }
    }()

    /// Adds the set-bit positions of `folded` (a zigzag-coded residual) to
    /// the 32-entry histogram.
    @inline(__always)
    private static func addToHistogram(_ folded: UInt32, into counts: inout [UInt32]) {
        addMask(byteBitMasks[Int(folded & 0xFF)], offset: 0, into: &counts)
        addMask(byteBitMasks[Int((folded >> 8) & 0xFF)], offset: 8, into: &counts)
        addMask(byteBitMasks[Int((folded >> 16) & 0xFF)], offset: 16, into: &counts)
        addMask(byteBitMasks[Int((folded >> 24) & 0xFF)], offset: 24, into: &counts)
    }

    @inline(__always)
    private static func addMask(_ mask: UInt8, offset: Int, into counts: inout [UInt32]) {
        var m = mask
        while m > 0 {
            let bit = m.trailingZeroBitCount
            counts[bit + offset] &+= 1
            m &= m - 1
        }
    }
}
