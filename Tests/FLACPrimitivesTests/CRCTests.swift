// SPDX-License-Identifier: LGPL-3.0-or-later
import Testing
@testable import FLACPrimitives

@Suite struct CRCTests {

    /// CRC-8 (poly 0x07, init 0, MSB-first, no reflection, no final XOR) of
    /// "123456789" == 0xF4, independently verified against a bit-serial
    /// reference (this is the raw form of the CRC-8/ITU check value 0xA1,
    /// whose final XOR is 0x55).
    @Test func crc8MatchesReference() {
        var c = CRC8()
        c.update(Array("123456789".utf8))
        #expect(c.value == 0xF4)
    }

    @Test func crc8OfSequentialBytes() {
        var c = CRC8()
        c.update([0x00, 0x01, 0x02, 0x03, 0x04])
        #expect(c.value == 0xE3)
    }

    /// CRC-16/BUYPASS (poly 0x8005, init 0, no reflection) of "123456789" ==
    /// 0xFEE8 — the standard published check value, exactly FLAC's frame
    /// footer CRC.
    @Test func crc16MatchesReference() {
        var c = CRC16()
        c.update(Array("123456789".utf8))
        #expect(c.value == 0xFEE8)
    }

    @Test func crcOfEmptyIsInit() {
        #expect(CRC8().value == 0)
        #expect(CRC16().value == 0)
    }

    @Test func crc8BitSerialCrossCheck() {
        // The table-driven CRC must agree with a bit-serial definition.
        var rng = SystemRandomNumberGenerator()
        for _ in 0..<100 {
            let data = (0..<Int.random(in: 0...64, using: &rng))
                .map { _ in UInt8.random(in: 0...255, using: &rng) }
            var table = CRC8()
            table.update(data)
            #expect(table.value == Self.bitSerialCRC8(data))
        }
    }

    @Test func crc16BitSerialCrossCheck() {
        var rng = SystemRandomNumberGenerator()
        for _ in 0..<100 {
            let data = (0..<Int.random(in: 0...64, using: &rng))
                .map { _ in UInt8.random(in: 0...255, using: &rng) }
            var table = CRC16()
            table.update(data)
            #expect(table.value == Self.bitSerialCRC16(data))
        }
    }

    private static func bitSerialCRC8(_ data: [UInt8]) -> UInt8 {
        var c: UInt8 = 0
        for b in data {
            c ^= b
            for _ in 0..<8 {
                c = (c & 0x80) != 0 ? (c << 1) ^ 0x07 : (c << 1)
            }
        }
        return c
    }

    private static func bitSerialCRC16(_ data: [UInt8]) -> UInt16 {
        var c: UInt16 = 0
        for b in data {
            c ^= UInt16(b) << 8
            for _ in 0..<8 {
                c = (c & 0x8000) != 0 ? (c << 1) ^ 0x8005 : (c << 1)
            }
        }
        return c
    }
}
