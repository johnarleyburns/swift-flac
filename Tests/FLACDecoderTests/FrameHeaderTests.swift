// SPDX-License-Identifier: LGPL-3.0-or-later
import Testing
@testable import FLACDecoder
@testable import FLACModel
@testable import FLACPrimitives

@Suite struct FrameHeaderTests {

    /// A canonical STREAMINFO for header tests that defer rate/depth.
    static let streamInfo = StreamInfo(
        minBlockSize: 4096, maxBlockSize: 4096,
        minFrameSize: 0, maxFrameSize: 0,
        sampleRate: 44100, channelCount: 2, bitDepth: 16,
        totalSamples: 0, md5: [UInt8](repeating: 0, count: 16)
    )

    /// Builds frame-header bytes (without the CRC-8) from the given fields.
    func headerBytes(
        blocking: UInt64 = 0,
        blockCode: UInt64,
        rateCode: UInt64,
        channelCode: UInt64,
        depthCode: UInt64,
        codedNumber: UInt64,
        uncommonBlock: [(value: UInt64, bits: Int)] = [],
        uncommonRate: [UInt64] = []
    ) -> [UInt8] {
        var w = BitWriter()
        w.writeBits(0b111111111111100, 15)
        w.writeBit(blocking)
        w.writeBits(blockCode, 4)
        w.writeBits(rateCode, 4)
        w.writeBits(channelCode, 4)
        w.writeBits(depthCode, 3)
        w.writeBit(0)
        writeCodedNumber(codedNumber, into: &w)
        for item in uncommonBlock { w.writeBits(item.value, item.bits) }
        for bits in uncommonRate { w.writeBits(bits, 8) }
        return w.bytes
    }

    /// Appends the header CRC-8 and returns the full header.
    func completeHeader(_ bytes: [UInt8]) -> [UInt8] {
        var crc = CRC8()
        crc.update(bytes)
        return bytes + [crc.value]
    }

    func readHeader(_ bytes: [UInt8], streamInfo: StreamInfo = streamInfo) throws -> FrameHeader? {
        var r = BitReader(InMemorySource(bytes))
        return try FrameReader.readHeader(streamInfo: streamInfo, from: &r)
    }

    @Test func canonicalCDAudioHeader() throws {
        // Spec Appendix U: 44.1 kHz / 16-bit / mid-side / block 4096 / frame 5.
        let bytes = completeHeader(headerBytes(
            blockCode: 0b1100, rateCode: 0b1001,
            channelCode: 0b1010, depthCode: 0b100,
            codedNumber: 5
        ))
        // Bytes 0–4 must be FF F8 C9 A8 05 per the appendix map.
        #expect(Array(bytes.prefix(5)) == [0xFF, 0xF8, 0xC9, 0xA8, 0x05])

        let header = try #require(try readHeader(bytes))
        #expect(header.blockingStrategy == .fixed)
        #expect(header.blockSize == 4096)
        #expect(header.sampleRate == 44100)
        #expect(header.channelAssignment == .midSide)
        #expect(header.bitDepth == 16)
        #expect(header.codedNumber == 5)
    }

    @Test func uncommonBlockSizeForms() throws {
        // 8-bit uncommon: block size 1 (stored 0) — the last-frame legal case.
        let h8 = completeHeader(headerBytes(
            blockCode: 0b0110, rateCode: 0b1001, channelCode: 0b0001,
            depthCode: 0b100, codedNumber: 0, uncommonBlock: [(value: 0, bits: 8)]
        ))
        // 16-bit uncommon: block size 8 (stored 7) — the spec Part X frame.
        let h16 = completeHeader(headerBytes(
            blockCode: 0b0111, rateCode: 0b1001, channelCode: 0b0000,
            depthCode: 0b100, codedNumber: 0, uncommonBlock: [(value: 7, bits: 16)]
        ))
        var reader16 = BitReader(InMemorySource(h16))
        let header16 = try #require(try FrameReader.readHeader(streamInfo: Self.streamInfo, from: &reader16))
        #expect(header16.blockSize == 8)

        var reader8 = BitReader(InMemorySource(h8))
        let header8 = try #require(try FrameReader.readHeader(streamInfo: Self.streamInfo, from: &reader8))
        #expect(header8.blockSize == 1)
        #expect(Array(h8.prefix(4)) == [0xFF, 0xF8, 0x69, 0x18]) // matches Part X §X.4
    }

    @Test func uncommonBlockSize65536Forbidden() throws {
        let bytes = completeHeader(headerBytes(
            blockCode: 0b0111, rateCode: 0b1001, channelCode: 0b0001,
            depthCode: 0b100, codedNumber: 0, uncommonBlock: [(value: 65_535, bits: 16)]
        ))
        #expect(throws: FLACError.forbiddenPattern("block size 65536")) {
            _ = try readHeader(bytes)
        }
    }

    @Test func uncommonSampleRateForms() throws {
        // u(8) kHz: 12 kHz.
        let khz = try #require(try readHeader(completeHeader(headerBytes(
            blockCode: 0b1100, rateCode: 0b1100, channelCode: 0b0000,
            depthCode: 0b100, codedNumber: 0, uncommonRate: [12]
        ))))
        #expect(khz.sampleRate == 12_000)

        // u(16) Hz: 12345 Hz.
        var w = BitWriter()
        w.writeBits(0b111111111111100, 15)
        w.writeBit(0)
        w.writeBits(0b1100, 4)
        w.writeBits(0b1101, 4)
        w.writeBits(0b0000, 4)
        w.writeBits(0b100, 3)
        w.writeBit(0)
        writeCodedNumber(0, into: &w)
        w.writeBits(12345, 16)
        var crc = CRC8()
        crc.update(w.bytes)
        w.writeBits(UInt64(crc.value), 8)
        var r = BitReader(InMemorySource(w.bytes))
        let hz = try #require(try FrameReader.readHeader(streamInfo: Self.streamInfo, from: &r))
        #expect(hz.sampleRate == 12_345)

        // u(16) Hz÷10: 44100 → stored 4410.
        var w2 = BitWriter()
        w2.writeBits(0b111111111111100, 15)
        w2.writeBit(0)
        w2.writeBits(0b1100, 4)
        w2.writeBits(0b1110, 4)
        w2.writeBits(0b0000, 4)
        w2.writeBits(0b100, 3)
        w2.writeBit(0)
        writeCodedNumber(0, into: &w2)
        w2.writeBits(4410, 16)
        var crc2 = CRC8()
        crc2.update(w2.bytes)
        w2.writeBits(UInt64(crc2.value), 8)
        var r2 = BitReader(InMemorySource(w2.bytes))
        let hz10 = try #require(try FrameReader.readHeader(streamInfo: Self.streamInfo, from: &r2))
        #expect(hz10.sampleRate == 44_100)
    }

    @Test func rateAndDepthDeferToStreamInfo() throws {
        // Rate code 0b0000 and depth code 0b000 carry no value.
        let header = try #require(try readHeader(completeHeader(headerBytes(
            blockCode: 0b1100, rateCode: 0b0000, channelCode: 0b0010,
            depthCode: 0b000, codedNumber: 0
        ))))
        #expect(header.sampleRate == 44100)
        #expect(header.bitDepth == 16)
        #expect(header.channelAssignment == .independent(channelCount: 3))
    }

    @Test func codedNumberExtendedForms() throws {
        // A sample number beyond 127 uses the extended UTF-8 form; 51 billion
        // is the RFC's worked example (7-byte 0xFE-lead sequence). Carried in
        // a variable-block-size header (sample numbers allow 36 bits).
        let bytes = completeHeader(headerBytes(
            blocking: 1,
            blockCode: 0b1100, rateCode: 0b1001, channelCode: 0b0001,
            depthCode: 0b100, codedNumber: 51_000_000_000
        ))
        #expect(Array(bytes.prefix(4)) == [0xFF, 0xF9, 0xC9, 0x18])
        let header = try #require(try readHeader(bytes))
        #expect(header.blockingStrategy == .variable)
        #expect(header.codedNumber == 51_000_000_000)
    }

    @Test func forbiddenAndReservedCodesRejected() throws {
        // Sample rate code 0b1111 is forbidden.
        #expect(throws: FLACError.forbiddenPattern("sample rate 0b1111")) {
            _ = try readHeader(completeHeader(headerBytes(
                blockCode: 0b1100, rateCode: 0b1111, channelCode: 0b0001,
                depthCode: 0b100, codedNumber: 0
            )))
        }
        // Bit depth code 0b011 is reserved.
        #expect(throws: FLACError.reservedValue(field: "bit depth code", value: 0b011)) {
            _ = try readHeader(completeHeader(headerBytes(
                blockCode: 0b1100, rateCode: 0b1001, channelCode: 0b0001,
                depthCode: 0b011, codedNumber: 0
            )))
        }
        // Channel codes 0b1011...0b1111 are reserved.
        #expect(throws: FLACError.reservedValue(field: "channel code", value: 0b1011)) {
            _ = try readHeader(completeHeader(headerBytes(
                blockCode: 0b1100, rateCode: 0b1001, channelCode: 0b1011,
                depthCode: 0b100, codedNumber: 0
            )))
        }
        // Block code 0b0000 is reserved.
        #expect(throws: FLACError.reservedValue(field: "block size code", value: 0)) {
            _ = try readHeader(completeHeader(headerBytes(
                blockCode: 0b0000, rateCode: 0b1001, channelCode: 0b0001,
                depthCode: 0b100, codedNumber: 0
            )))
        }
        // Reserved header bit not 0.
        var w = BitWriter()
        w.writeBits(0b111111111111100, 15)
        w.writeBit(0)
        w.writeBits(0b1100, 4)
        w.writeBits(0b1001, 4)
        w.writeBits(0b0001, 4)
        w.writeBits(0b100, 3)
        w.writeBit(1) // reserved bit set
        writeCodedNumber(0, into: &w)
        #expect(throws: FLACError.self) {
            _ = try readHeader(completeHeader(w.bytes))
        }
        // Bad sync.
        var bad = BitWriter()
        bad.writeBits(0b111111111111101, 15)
        bad.writeBit(0)
        #expect(throws: FLACError.self) {
            _ = try readHeader(bad.bytes)
        }
    }

    @Test func cleanEndOfStreamReturnsNil() throws {
        // Empty tail after a complete stream: no bytes at all.
        var r = BitReader(InMemorySource([]))
        #expect(try FrameReader.readHeader(streamInfo: Self.streamInfo, from: &r) == nil)

        // A byte-aligned position with zero remaining bytes is also clean.
        var r2 = BitReader(InMemorySource([0xFF, 0xFF]))
        _ = try r2.readBits(16)
        #expect(try FrameReader.readHeader(streamInfo: Self.streamInfo, from: &r2) == nil)
    }

    @Test func truncatedHeaderThrows() throws {
        // Sync + strategy + codes but the stream ends before the CRC-8.
        var r = BitReader(InMemorySource(headerBytes(
            blockCode: 0b1100, rateCode: 0b1001, channelCode: 0b0001,
            depthCode: 0b100, codedNumber: 0
        )))
        #expect(throws: FLACError.self) {
            _ = try FrameReader.readHeader(streamInfo: Self.streamInfo, from: &r)
        }
    }
}
