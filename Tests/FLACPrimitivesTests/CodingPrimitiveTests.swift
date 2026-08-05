// SPDX-License-Identifier: LGPL-3.0-or-later
import Testing
@testable import FLACPrimitives

@Suite struct CodingPrimitiveTests {

    @Test(arguments: [0, 1, -1, 2, -2, 38, -39, 2147483647, -2147483647])
    func zigzagRoundTrips(_ r: Int32) {
        #expect(unzigzag(zigzag(r)) == r)
    }

    @Test func zigzagKnownValues() {
        #expect(zigzag(0) == 0)
        #expect(zigzag(-1) == 1)
        #expect(zigzag(1) == 2)
        #expect(zigzag(-2) == 3)
        #expect(zigzag(2_147_483_647) == 4_294_967_294)
        #expect(zigzag(-2_147_483_647) == 4_294_967_293)
    }

    @Test func riceExampleFromRFC() throws {
        // RFC §9.2.7.2: folded value 38, m = 3 → code word 0b00001110.
        // The residual whose folded value is 38 is unzigzag(38) = 19.
        var w = BitWriter()
        riceEncodePartition([unzigzag(38)][...], m: 3, into: &w)
        #expect(w.bytes.first == 0b00001110)
    }

    @Test func ricePartitionRoundTrips() throws {
        // Small residuals work with any parameter; the extremes need an m big
        // enough that their unary quotients stay small.
        let small: [Int32] = [0, 1, -1, 2, -2, 300, -300]
        for m in [0, 1, 2, 3, 8, 14] {
            var w = BitWriter()
            riceEncodePartition(small[...], m: m, into: &w)
            w.alignToByte()
            var r = BitReader(InMemorySource(w.bytes))
            let decoded = try riceDecodePartition(count: small.count, m: m, from: &r)
            #expect(decoded == small, "m=\(m)")
        }
        let large: [Int32] = [2_147_483_647, -2_147_483_647, 1_000_000_000]
        for m in [8, 14, 30] {
            var w = BitWriter()
            riceEncodePartition(large[...], m: m, into: &w)
            w.alignToByte()
            var r = BitReader(InMemorySource(w.bytes))
            let decoded = try riceDecodePartition(count: large.count, m: m, from: &r)
            #expect(decoded == large, "m=\(m)")
        }
    }

    @Test(arguments: [0, 0x7F, 0x80, 0x7FF, 0x800, 0xFFFF, 0x1_0000, 0x1F_FFFF, 0x20_0000, 0x3FF_FFFF, 0x400_0000, 0x7FFF_FFFF, 0x8000_0000, 51_000_000_000])
    func codedNumberRoundTrips(_ value: UInt64) throws {
        var w = BitWriter()
        writeCodedNumber(value, into: &w)
        w.alignToByte()
        var r = BitReader(InMemorySource(w.bytes))
        #expect(try readCodedNumber(from: &r) == value)
    }

    @Test func codedNumberRFCWorkedExample() throws {
        // RFC §9.1.5: 51 billion samples → the 7-byte 0xFE-lead sequence.
        var w = BitWriter()
        writeCodedNumber(51_000_000_000, into: &w)
        #expect(w.bytes == [0b11111110, 0b10101111, 0b10011111, 0b10110101, 0b10100011, 0b10111000, 0b10000000])
    }

    @Test func codedNumberByteCounts() {
        // Each range in Table 18 uses the minimal number of bytes.
        var w = BitWriter()
        writeCodedNumber(0x7F, into: &w)
        #expect(w.bytes.count == 1)
        w = BitWriter()
        writeCodedNumber(0x80, into: &w)
        #expect(w.bytes.count == 2)
        w = BitWriter()
        writeCodedNumber(0x7FF, into: &w)
        #expect(w.bytes.count == 2)
        w = BitWriter()
        writeCodedNumber(0x800, into: &w)
        #expect(w.bytes.count == 3)
        w = BitWriter()
        writeCodedNumber(0xFFFF, into: &w)
        #expect(w.bytes.count == 3)
        w = BitWriter()
        writeCodedNumber(0x1_0000, into: &w)
        #expect(w.bytes.count == 4)
        w = BitWriter()
        writeCodedNumber(0x20_0000, into: &w)
        #expect(w.bytes.count == 5)
        w = BitWriter()
        writeCodedNumber(0x400_0000, into: &w)
        #expect(w.bytes.count == 6)
        w = BitWriter()
        writeCodedNumber(0x8000_0000, into: &w)
        #expect(w.bytes.count == 7)
    }

    @Test func codedNumberRejectsBadContinuation() {
        // Lead 0xC0 (2-byte form) followed by a non-continuation byte.
        var r = BitReader(InMemorySource([0xC0, 0x00]))
        #expect(throws: FLACError.self) { _ = try readCodedNumber(from: &r) }
    }

    @Test func codedNumberRejectsContinuationLead() {
        var r = BitReader(InMemorySource([0x80]))
        #expect(throws: FLACError.self) { _ = try readCodedNumber(from: &r) }
    }
}
