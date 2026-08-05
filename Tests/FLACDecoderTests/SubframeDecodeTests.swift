// SPDX-License-Identifier: LGPL-3.0-or-later
import Testing
@testable import FLACDecoder
@testable import FLACModel
@testable import FLACPrimitives

@Suite struct SubframeDecodeTests {

    /// Decodes subframe bits and materializes the samples (wasted bits NOT
    /// applied — the model records them and the caller shifts).
    func decode(_ bytes: [UInt8], blockSize: Int, depth: Int) throws -> (Subframe, [Int64]) {
        var r = BitReader(InMemorySource(bytes))
        let subframe = try SubframeReader.read(blockSize: blockSize, subframeBitDepth: depth, from: &r)
        return (subframe, subframe.samples(blockSize: blockSize))
    }

    @Test func constantSubframe() throws {
        var w = BitWriter()
        w.writeBit(0)
        w.writeBits(0b000000, 6)
        w.writeBit(0) // no wasted bits
        w.writeSigned(12345, 16)
        w.alignToByte()

        let (sf, samples) = try decode(w.bytes, blockSize: 64, depth: 16)
        #expect(sf.wastedBits == 0)
        #expect(samples == [Int64](repeating: 12345, count: 64))
    }

    @Test func verbatimSubframe() throws {
        let values: [Int64] = [100, -200, 32767, -32768, 0]
        var w = BitWriter()
        w.writeBit(0)
        w.writeBits(0b000001, 6)
        w.writeBit(0)
        for v in values { w.writeSigned(v, 16) }
        w.alignToByte()

        let (sf, samples) = try decode(w.bytes, blockSize: values.count, depth: 16)
        #expect(sf == .verbatim(values, wastedBits: 0))
        #expect(samples == values)
    }

    @Test func wastedBitsRecovered() throws {
        // RFC D.1's first subframe shape: verbatim, 2 wasted bits, 14-bit
        // sample 6397 → 25588 after the caller's shift.
        var w = BitWriter()
        w.writeBit(0)
        w.writeBits(0b000001, 6)
        w.writeBit(1) // wasted flag
        w.writeUnary(1) // k − 1 = 1 → k = 2
        w.writeSigned(6397, 14)
        w.alignToByte()

        let (sf, samples) = try decode(w.bytes, blockSize: 1, depth: 16)
        #expect(sf.wastedBits == 2)
        #expect(samples == [6397])
        #expect(samples.map { $0 << Int64(sf.wastedBits) } == [25588])
    }

    @Test func wastedBitsEqualToDepthRejected() throws {
        var w = BitWriter()
        w.writeBit(0)
        w.writeBits(0b000001, 6)
        w.writeBit(1)
        w.writeUnary(15) // k = 16 == depth
        var r = BitReader(InMemorySource(w.bytes))
        #expect(throws: FLACError.invalidSubframe("wasted bits 16 >= subframe bit depth 16")) {
            _ = try SubframeReader.read(blockSize: 4, subframeBitDepth: 16, from: &r)
        }
    }

    @Test func fixedPredictorOrders() throws {
        // A linear ramp: order 2 exactly predicts it (residuals all zero).
        let ramp: [Int64] = (0..<2048).map { Int64($0 * 3 - 1000) }
        for order in 0...4 {
            var w = BitWriter()
            w.writeBit(0)
            w.writeBits(UInt64(0b001000 + order), 6)
            w.writeBit(0)
            for i in 0..<order { w.writeSigned(ramp[i], 16) }
            let all = residuals(for: ramp, order: order)
            writeResidual(Array(all[order...]), into: &w)
            w.alignToByte()

            let (sf, samples) = try decode(w.bytes, blockSize: ramp.count, depth: 16)
            #expect(sf.wastedBits == 0)
            #expect(samples == ramp, "order \(order)")
        }
    }

    /// Computes the fixed-predictor residuals for `samples` at `order`
    /// (full-length; the first `order` entries are the warm-ups, not coded).
    func residuals(for samples: [Int64], order: Int) -> [Int64] {
        var diffs = samples
        if order > 0 {
            for _ in 0..<order {
                var next = [Int64](repeating: 0, count: diffs.count)
                for n in 1..<diffs.count { next[n] = diffs[n] - diffs[n - 1] }
                diffs = next
            }
        }
        return diffs
    }

    /// Writes a coded residual (4-bit params, partition order 0): the escape
    /// with b = 0 for an all-zero residual, else Rice m = 0.
    func writeResidual(_ residual: [Int64], into w: inout BitWriter) {
        w.writeBits(0b00, 2) // method: 4-bit Rice parameters
        w.writeBits(0b0000, 4) // partition order 0
        if residual.allSatisfy({ $0 == 0 }) {
            w.writeBits(0b1111, 4) // escape
            w.writeBits(0, 5) // b = 0
        } else {
            w.writeBits(0, 4) // Rice parameter 0 (unary only)
            for r in residual {
                let folded: Int64 = r >= 0 ? 2 * r : -2 * r - 1
                w.writeUnary(UInt64(folded))
            }
        }
    }

    @Test func riceResidualWithTails() throws {
        // Encode residuals with Rice m = 3, matching the RFC §9.2.7.2 example
        // shape: folded 38 → code word 0b00001110.
        var w = BitWriter()
        w.writeBit(0)
        w.writeBits(0b001000, 6) // fixed order 0
        w.writeBit(0)
        w.writeBits(0b00, 2)
        w.writeBits(0b0000, 4)
        w.writeBits(0b0011, 4) // Rice parameter 3
        w.writeBits(0b00001110, 8) // the RFC's code word for folded 38
        w.alignToByte()

        let (sf, samples) = try decode(w.bytes, blockSize: 1, depth: 16)
        guard case .fixed = sf else {
            Issue.record("not fixed"); return
        }
        #expect(samples == [19])
    }

    @Test func lpcSubframeWithPartitionsAndEscape() throws {
        // A mono, 8-bit, LPC order-3 subframe shaped like RFC example 3:
        // warm-ups [0, 79, 111], precision 4, shift 2, coeffs [7, −6, 2],
        // then a 4-partition residual with one escaped partition.
        let warmup: [Int64] = [0, 79, 111]
        let coeffs: [Int32] = [7, -6, 2]
        let shift = 2
        // Desired output samples (RFC D.3 Table 49).
        let expected: [Int64] = [0, 79, 111, 78, 8, -61, -90, -68, -13, 42, 67, 53, 13, -27, -46, -38, -12, 14, 24, 19, 6, -4, -5, 0]

        // Compute residuals by forward application of the predictor.
        let x = expected
        var residuals = [Int64]()
        for n in 3..<x.count {
            let pred = (Int64(coeffs[0]) * x[n - 1] + Int64(coeffs[1]) * x[n - 2] + Int64(coeffs[2]) * x[n - 3]) >> Int64(shift)
            residuals.append(x[n] - pred)
        }
        #expect(residuals == [3, -1, -13, -10, -6, 2, 8, 8, 6, 0, -3, -5, -4, -1, 1, 1, 4, 2, 2, 2, 0])

        var w = BitWriter()
        w.writeBit(0)
        w.writeBits(0b100010, 6) // LPC order 3 (v − 31 = 3)
        w.writeBit(0)
        for v in warmup { w.writeSigned(v, 8) }
        w.writeBits(0b0011, 4) // precision − 1 = 3 → precision 4
        w.writeSigned(Int64(shift), 5)
        for c in coeffs { w.writeSigned(Int64(c), 4) }
        // Residual: method 4-bit params, partition order 2 → 4 partitions of
        // 6, the first short by the predictor order (3).
        w.writeBits(0b00, 2)
        w.writeBits(0b0010, 4)
        // Partition 0 (3 samples): Rice m = 3; folds of [3, −1, −13] = [6, 1, 25].
        w.writeBits(0b0011, 4)
        for folded in [6, 1, 25] { writeRice(folded, m: 3, into: &w) }
        // Partition 1 (6 samples): escape, b = 5; residuals −10, −6, 2, 8, 8, 6.
        w.writeBits(0b1111, 4)
        w.writeBits(0b00101, 5)
        for v in [-10, -6, 2, 8, 8, 6] { w.writeSigned(Int64(v), 5) }
        // Partition 2 (6 samples): Rice m = 2; folds of [0, −3, −5, −4, −1, 1] = [0, 5, 9, 7, 1, 2].
        w.writeBits(0b0010, 4)
        for folded in [0, 5, 9, 7, 1, 2] { writeRice(folded, m: 2, into: &w) }
        // Partition 3 (6 samples): Rice m = 1; folds of [1, 4, 2, 2, 2, 0] = [2, 8, 4, 4, 4, 0].
        w.writeBits(0b0001, 4)
        for folded in [2, 8, 4, 4, 4, 0] { writeRice(folded, m: 1, into: &w) }
        w.alignToByte()

        let (sf, samples) = try decode(w.bytes, blockSize: expected.count, depth: 8)
        guard case .lpc(let order, let warm, let precision, let s, let c, _, _) = sf else {
            Issue.record("not lpc"); return
        }
        #expect(order == 3)
        #expect(warm == warmup)
        #expect(precision == 4)
        #expect(s == shift)
        #expect(c == coeffs)
        #expect(samples == expected)
    }

    /// Writes one Rice code word for a zigzag-folded value at parameter `m`.
    func writeRice(_ folded: Int, m: Int, into w: inout BitWriter) {
        w.writeUnary(UInt64(folded >> m))
        if m > 0 {
            w.writeBits(UInt64(folded & ((1 << m) - 1)), m)
        }
    }

    @Test func lpcForbiddenPatternsRejected() throws {
        // Precision code 0b1111 is forbidden.
        var w = BitWriter()
        w.writeBit(0)
        w.writeBits(0b100000, 6) // LPC order 1
        w.writeBit(0)
        w.writeSigned(100, 16)
        w.writeBits(0b1111, 4) // precision − 1 = 15 → forbidden
        w.alignToByte()
        var r = BitReader(InMemorySource(w.bytes))
        #expect(throws: FLACError.forbiddenPattern("qlp precision 0b1111")) {
            _ = try SubframeReader.read(blockSize: 16, subframeBitDepth: 16, from: &r)
        }

        // Negative shift is forbidden.
        var w2 = BitWriter()
        w2.writeBit(0)
        w2.writeBits(0b100000, 6)
        w2.writeBit(0)
        w2.writeSigned(100, 16)
        w2.writeBits(0b0000, 4) // precision 1
        w2.writeSigned(-1, 5) // negative shift
        w2.alignToByte()
        var r2 = BitReader(InMemorySource(w2.bytes))
        #expect(throws: FLACError.forbiddenPattern("negative shift")) {
            _ = try SubframeReader.read(blockSize: 16, subframeBitDepth: 16, from: &r2)
        }
    }

    @Test func reservedSubframeTypesRejected() throws {
        for type in [UInt64(0b000010), 0b000111, 0b001101, 0b011111] {
            var w = BitWriter()
            w.writeBit(0)
            w.writeBits(type, 6)
            w.writeBit(0)
            var r = BitReader(InMemorySource(w.bytes))
            #expect(throws: FLACError.self) {
                _ = try SubframeReader.read(blockSize: 4, subframeBitDepth: 16, from: &r)
            }
        }
        // Mandatory zero bit must be 0.
        var w = BitWriter()
        w.writeBit(1)
        var r = BitReader(InMemorySource(w.bytes))
        #expect(throws: FLACError.self) {
            _ = try SubframeReader.read(blockSize: 4, subframeBitDepth: 16, from: &r)
        }
    }

    @Test func residualValidation() throws {
        // Block size not divisible by 2^p.
        var w = BitWriter()
        w.writeBits(0b00, 2)
        w.writeBits(0b0010, 4) // p = 2 → 4 partitions; block 6 not divisible by 4.
        w.alignToByte()
        var r = BitReader(InMemorySource(w.bytes))
        #expect(throws: FLACError.invalidSubframe("block size 6 not divisible by 4")) {
            _ = try SubframeReader.readResidual(blockSize: 6, predictorOrder: 0, from: &r)
        }

        // Partition size must exceed the predictor order.
        var w2 = BitWriter()
        w2.writeBits(0b00, 2)
        w2.writeBits(0b0000, 4) // p = 0 → partition = block; block 4 == order 4.
        w2.alignToByte()
        var r2 = BitReader(InMemorySource(w2.bytes))
        #expect(throws: FLACError.invalidSubframe("partition size 4 <= predictor order 4")) {
            _ = try SubframeReader.readResidual(blockSize: 4, predictorOrder: 4, from: &r2)
        }

        // Reserved residual method.
        var w3 = BitWriter()
        w3.writeBits(0b10, 2)
        w3.alignToByte()
        var r3 = BitReader(InMemorySource(w3.bytes))
        #expect(throws: FLACError.reservedValue(field: "residual method", value: 2)) {
            _ = try SubframeReader.readResidual(blockSize: 4, predictorOrder: 0, from: &r3)
        }
    }

    @Test func escapedZeroWidthPartition() throws {
        // Escape with b = 0: all-zero partition, no further bits stored.
        var w = BitWriter()
        w.writeBits(0b00, 2)
        w.writeBits(0b0000, 4)
        w.writeBits(0b1111, 4) // escape
        w.writeBits(0, 5) // b = 0
        w.alignToByte()
        var r = BitReader(InMemorySource(w.bytes))
        let residual = try SubframeReader.readResidual(blockSize: 16, predictorOrder: 0, from: &r)
        #expect(residual == [Int32](repeating: 0, count: 16))
    }
}
