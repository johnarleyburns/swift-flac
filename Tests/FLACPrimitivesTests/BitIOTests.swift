// SPDX-License-Identifier: LGPL-3.0-or-later
import Testing
@testable import FLACPrimitives

@Suite struct BitIOTests {

    @Test func writeThenReadRoundTripsArbitraryFields() throws {
        var w = BitWriter()
        w.writeBits(0b101, 3)
        w.writeUnary(7)
        w.writeSigned(-13, 8)
        w.writeBits(0xABCD, 16)
        w.writeBit(1)
        w.alignToByte()

        var r = BitReader(InMemorySource(w.bytes))
        #expect(try r.readBits(3) == 0b101)
        #expect(try r.readUnary() == 7)
        #expect(try r.readSigned(8) == -13)
        #expect(try r.readBits(16) == 0xABCD)
        #expect(try r.readBit() == 1)
    }

    @Test(arguments: [1, 2, 7, 8, 15, 16, 31, 32, 57])
    func widthBoundariesRoundTrip(_ n: Int) throws {
        let value = UInt64.random(in: 0...((UInt64(1) << UInt64(n)) - 1))
        var w = BitWriter()
        w.writeBits(value, n)
        w.alignToByte()
        var r = BitReader(InMemorySource(w.bytes))
        #expect(try r.readBits(n) == value)
    }

    @Test func wideValuesUseComposition() throws {
        let v: UInt64 = 0xFFFF_FFFF_FFFF // 48-bit
        var w = BitWriter()
        w.writeBitsWide(v, 48)
        w.alignToByte()
        var r = BitReader(InMemorySource(w.bytes))
        #expect(try r.readBitsWide(48) == v)

        let v64: UInt64 = 0xDEAD_BEEF_CAFE_F00D
        var w2 = BitWriter()
        w2.writeBitsWide(v64, 64)
        w2.alignToByte()
        var r2 = BitReader(InMemorySource(w2.bytes))
        #expect(try r2.readBitsWide(64) == v64)
    }

    @Test func chunkingDoesNotAffectOutput() {
        var a = BitWriter()
        var b = BitWriter()
        for _ in 0..<1000 { a.writeBits(0b1101, 4) }
        for _ in 0..<500 { b.writeBits(0b11011101, 8) }
        #expect(a.bytes == b.bytes)
    }

    @Test func truncatedSourceThrows() {
        var r = BitReader(InMemorySource([0xFF]))
        #expect(throws: FLACError.self) { _ = try r.readBits(16) }
    }

    @Test func unaryRoundTripsAtBoundaries() throws {
        for q in [UInt64(0), 1, 7, 31, 32, 100] {
            var w = BitWriter()
            w.writeUnary(q)
            w.alignToByte()
            var r = BitReader(InMemorySource(w.bytes))
            #expect(try r.readUnary() == q)
        }
    }

    @Test func signedExtremesRoundTrip() throws {
        for n in [1, 8, 16, 24, 33, 57] {
            let lo = -Int64(1) << (n - 1)
            let hi = (Int64(1) << (n - 1)) - 1
            for v in [lo, hi, Int64(0), lo / 2] {
                var w = BitWriter()
                w.writeSigned(v, n)
                w.alignToByte()
                var r = BitReader(InMemorySource(w.bytes))
                #expect(try r.readSigned(n) == v, "n=\(n) v=\(v)")
            }
        }
    }

    @Test func bitPositionTracksConsumption() throws {
        var w = BitWriter()
        w.writeBits(0b10101010, 8)
        w.writeBits(0b101, 3)
        w.alignToByte()
        var r = BitReader(InMemorySource(w.bytes))
        _ = try r.readBits(4)
        #expect(r.bitPosition == 4)
        _ = try r.readBits(4)
        #expect(r.bitPosition == 8)
        _ = try r.readBits(3)
        #expect(r.bitPosition == 11)
        r.alignToByte()
        #expect(r.bitPosition == 16)
    }

    @Test func consumedBytesAreReported() throws {
        var w = BitWriter()
        w.writeBits(0xAA, 8)
        w.writeBits(0xBB, 8)
        w.writeBits(0xCC, 8)
        var consumed: [UInt8] = []
        var r = BitReader(InMemorySource(w.bytes))
        r.onByteConsumed = { consumed.append($0) }
        _ = try r.readBits(4) // no complete byte yet
        #expect(consumed == [])
        _ = try r.readBits(16) // completes 0xAA and 0xBB
        #expect(consumed == [0xAA, 0xBB])
        r.alignToByte() // completes 0xCC
        #expect(consumed == [0xAA, 0xBB, 0xCC])
    }
}

@Suite struct InMemoryTests {
    @Test func sourceReadsAndSeeks() throws {
        var s = InMemorySource([1, 2, 3, 4, 5])
        var buf = [UInt8](repeating: 0, count: 2)
        #expect(try buf.withUnsafeMutableBytes { try s.read(into: $0) } == 2)
        #expect(buf == [1, 2])
        #expect(try buf.withUnsafeMutableBytes { try s.read(into: $0) } == 2)
        #expect(buf == [3, 4])
        #expect(try buf.withUnsafeMutableBytes { try s.read(into: $0) } == 1)
        #expect(buf[0] == 5)
        #expect(try buf.withUnsafeMutableBytes { try s.read(into: $0) } == 0)
        try s.seek(toByteOffset: 0)
        #expect(try buf.withUnsafeMutableBytes { try s.read(into: $0) } == 2)
        #expect(s.length == 5)
    }

    @Test func sinkAppendsOverwritesAndSeeks() throws {
        var s = InMemorySink()
        [UInt8]([1, 2, 3, 4]).withUnsafeBytes { try! s.write($0) }
        #expect(s.bytes == [1, 2, 3, 4])
        try s.seek(toByteOffset: 1)
        [UInt8]([9, 9]).withUnsafeBytes { try! s.write($0) } // overwrites in place
        #expect(s.bytes == [1, 9, 9, 4])
        try s.seek(toByteOffset: 4)
        [UInt8]([5, 6, 7]).withUnsafeBytes { try! s.write($0) } // appends
        #expect(s.bytes == [1, 9, 9, 4, 5, 6, 7])
        #expect(s.byteOffset == 7)
    }
}
