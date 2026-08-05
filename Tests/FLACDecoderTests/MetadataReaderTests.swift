// SPDX-License-Identifier: LGPL-3.0-or-later
import Testing
@testable import FLACDecoder
@testable import FLACModel
@testable import FLACPrimitives

@Suite struct MetadataReaderTests {

    /// Builds a metadata block on the wire: last-flag, type, length, body.
    func wireBlock(_ body: [UInt8], type: Int, isLast: Bool) -> [UInt8] {
        var w = BitWriter()
        w.writeBit(isLast ? 1 : 0)
        w.writeBits(UInt64(type), 7)
        w.writeBits(UInt64(body.count), 24)
        for byte in body { w.writeBits(UInt64(byte), 8) }
        return w.bytes
    }

    func readBlocks(_ bytes: [UInt8]) throws -> [MetadataBlock] {
        var r = BitReader(InMemorySource(bytes))
        return try MetadataReader.readAll(from: &r)
    }

    @Test func streamInfoRoundTripsFromWire() throws {
        // The canonical CD-audio STREAMINFO body (spec Appendix Y):
        // min=max block 4096, min frame 0, max frame 8192, 44100 Hz, 2ch,
        // 16-bit, 441000 samples, md5 00..0F.
        var w = BitWriter()
        w.writeBits(4096, 16)
        w.writeBits(4096, 16)
        w.writeBits(0, 24)
        w.writeBits(8192, 24)
        w.writeBits(44100, 20)
        w.writeBits(1, 3) // channels − 1
        w.writeBits(15, 5) // depth − 1
        w.writeBits(441000, 36)
        for b in (0..<16).map({ UInt8($0) }) { w.writeBits(UInt64(b), 8) }
        #expect(w.bytes.count == 34)

        let blocks = try readBlocks(wireBlock(w.bytes, type: 0, isLast: true))
        #expect(blocks.count == 1)
        guard case .streamInfo(let si) = blocks[0] else {
            Issue.record("not streaminfo"); return
        }
        #expect(si.minBlockSize == 4096)
        #expect(si.maxBlockSize == 4096)
        #expect(si.minFrameSize == 0)
        #expect(si.maxFrameSize == 8192)
        #expect(si.sampleRate == 44100)
        #expect(si.channelCount == 2)
        #expect(si.bitDepth == 16)
        #expect(si.totalSamples == 441000)
        #expect(si.md5 == (0..<16).map { UInt8($0) })
    }

    @Test func streamInfoValidationRejectsBadRanges() throws {
        func streamInfoBytes(
            minBlock: UInt64, maxBlock: UInt64, rate: UInt64 = 44100,
            channels: UInt64 = 2, depth: UInt64 = 16, total: UInt64 = 0
        ) -> [UInt8] {
            var w = BitWriter()
            w.writeBits(minBlock, 16)
            w.writeBits(maxBlock, 16)
            w.writeBits(0, 24)
            w.writeBits(0, 24)
            w.writeBits(rate, 20)
            w.writeBits(channels &- 1, 3)
            w.writeBits(depth &- 1, 5)
            w.writeBits(total, 36)
            for _ in 0..<16 { w.writeBits(0, 8) }
            return w.bytes
        }
        // Block size < 16 is forbidden outright.
        #expect(throws: FLACError.forbiddenPattern("block size < 16")) {
            _ = try readBlocks(wireBlock(streamInfoBytes(minBlock: 8, maxBlock: 4096), type: 0, isLast: true))
        }
        // min > max is invalid.
        #expect(throws: FLACError.self) {
            _ = try readBlocks(wireBlock(streamInfoBytes(minBlock: 4096, maxBlock: 16), type: 0, isLast: true))
        }
        // Bit depth below 4 is invalid (depth − 1 = 2 → depth 3).
        #expect(throws: FLACError.self) {
            _ = try readBlocks(wireBlock(streamInfoBytes(minBlock: 16, maxBlock: 16, depth: 3), type: 0, isLast: true))
        }
        // STREAMINFO body not 34 bytes.
        #expect(throws: FLACError.self) {
            _ = try readBlocks(wireBlock([1, 2, 3], type: 0, isLast: true))
        }
    }

    @Test func vorbisCommentUsesLittleEndianLengths() throws {
        var body = [UInt8]()
        let vendor = Array("SwiftFlac 1.0".utf8)
        body.append(contentsOf: le32(UInt32(vendor.count)))
        body.append(contentsOf: vendor)
        body.append(contentsOf: le32(2))
        let f1 = Array("TITLE=Chapter 1".utf8)
        body.append(contentsOf: le32(UInt32(f1.count)))
        body.append(contentsOf: f1)
        let f2 = Array("ARTIST=Public Domain".utf8)
        body.append(contentsOf: le32(UInt32(f2.count)))
        body.append(contentsOf: f2)

        let blocks = try readBlocks(wireBlock(body, type: 4, isLast: true))
        guard case .vorbisComment(let vc) = blocks[0] else {
            Issue.record("not vorbis"); return
        }
        #expect(vc.vendor == "SwiftFlac 1.0")
        #expect(vc.get("title") == "Chapter 1") // case-insensitive lookup
        #expect(vc.get("ARTIST") == "Public Domain")
        #expect(vc.fields.count == 2)
    }

    @Test func vorbisCommentRejectsMalformedFields() throws {
        // A field with no '=' must be rejected.
        var body = [UInt8]()
        body.append(contentsOf: le32(0))
        body.append(contentsOf: le32(1))
        body.append(contentsOf: le32(4))
        body.append(contentsOf: Array("NOEQ".utf8))
        #expect(throws: FLACError.self) {
            _ = try readBlocks(wireBlock(body, type: 4, isLast: true))
        }
        // A field name outside printable ASCII must be rejected.
        var body2 = [UInt8]()
        body2.append(contentsOf: le32(0))
        body2.append(contentsOf: le32(1))
        body2.append(contentsOf: le32(6))
        body2.append(contentsOf: Array("A\u{07}=x".utf8))
        #expect(throws: FLACError.self) {
            _ = try readBlocks(wireBlock(body2, type: 4, isLast: true))
        }
    }

    @Test func seekTableParsesPointsAndPlaceholders() throws {
        var body = [UInt8]()
        // Real point: sample 0, offset 0, 4096 samples.
        body.append(contentsOf: be64(0))
        body.append(contentsOf: be64(0))
        body.append(contentsOf: [0x10, 0x00])
        // Real point: sample 4096, offset 9000, 4096 samples.
        body.append(contentsOf: be64(4096))
        body.append(contentsOf: be64(9000))
        body.append(contentsOf: [0x10, 0x00])
        // Placeholder.
        body.append(contentsOf: be64(0xFFFF_FFFF_FFFF_FFFF))
        body.append(contentsOf: be64(0xFFFF_FFFF_FFFF_FFFF))
        body.append(contentsOf: [0xFF, 0xFF])

        let blocks = try readBlocks(wireBlock(body, type: 3, isLast: true))
        guard case .seekTable(let table) = blocks[0] else {
            Issue.record("not seektable"); return
        }
        #expect(table.points.count == 3)
        #expect(table.points[0].sampleNumber == 0)
        #expect(table.points[0].byteOffset == 0)
        #expect(table.points[0].frameSamples == 4096)
        #expect(table.points[1].sampleNumber == 4096)
        #expect(table.points[1].byteOffset == 9000)
        #expect(table.points[2].isPlaceholder)
        // Real points ascending and unique.
        let real = table.points.filter { !$0.isPlaceholder }.map(\.sampleNumber)
        #expect(real == real.sorted())
        #expect(Set(real).count == real.count)
    }

    @Test func seekTableLengthMustBeMultipleOf18() throws {
        #expect(throws: FLACError.self) {
            _ = try readBlocks(wireBlock([UInt8](repeating: 0, count: 17), type: 3, isLast: true))
        }
    }

    @Test func paddingApplicationAndReservedParse() throws {
        let blocks = try readBlocks(
            wireBlock([], type: 1, isLast: false)
                + wireBlock([0xAB, 0xCD, 0xEF], type: 7, isLast: false)
                + wireBlock([0x01, 0x02, 0x03, 0x04, 0xAA, 0xBB], type: 2, isLast: true)
        )
        #expect(blocks == [
            .padding(byteCount: 0),
            .reserved(type: 7, data: [0xAB, 0xCD, 0xEF]),
            .application(id: 0x01020304, data: [0xAA, 0xBB]),
        ])
    }

    @Test func pictureParsesAllFields() throws {
        var body = [UInt8]()
        body.append(contentsOf: be32(3)) // front cover
        let media = Array("image/png".utf8)
        body.append(contentsOf: be32(UInt32(media.count)))
        body.append(contentsOf: media)
        body.append(contentsOf: be32(0)) // empty description
        body.append(contentsOf: be32(640))
        body.append(contentsOf: be32(480))
        body.append(contentsOf: be32(24))
        body.append(contentsOf: be32(0))
        body.append(contentsOf: be32(4))
        body.append(contentsOf: [1, 2, 3, 4])

        let blocks = try readBlocks(wireBlock(body, type: 6, isLast: true))
        guard case .picture(let pic) = blocks[0] else {
            Issue.record("not picture"); return
        }
        #expect(pic.type == 3)
        #expect(pic.kind == .frontCover)
        #expect(pic.mediaType == "image/png")
        #expect(pic.width == 640)
        #expect(pic.height == 480)
        #expect(pic.colorDepth == 24)
        #expect(pic.data == [1, 2, 3, 4])
    }

    @Test func cueSheetParsesTracksAndIndexes() throws {
        var body = [UInt8]()
        // Catalog: 128 bytes.
        body.append(contentsOf: Array("CATALOG".utf8))
        body.append(contentsOf: [UInt8](repeating: 0, count: 128 - 7))
        body.append(contentsOf: be64(0)) // lead-in
        // isCDDA bit + 2071 reserved bits + track count 8 bits: 1 + 2071 + 8 = 2080 bits = 260 bytes.
        var w = BitWriter()
        w.writeBit(1) // is CD-DA
        writeZeroBits(2071, into: &w)
        w.writeBits(1, 8) // one track (plus the lead-out would make 2; keep 1 for brevity)
        w.alignToByte()
        body.append(contentsOf: w.bytes)
        #expect(w.bytes.count == 260)
        // Track: offset 0, number 1, ISRC 12 bytes, type 1, pre-emph 1,
        // reserved 110 bits, index count 8 → 8+8+96+1+1+110+8 = 232 bits = 29 bytes, then 1 index.
        var t = BitWriter()
        t.writeBitsWide(0, 64)
        t.writeBits(1, 8)
        for byte in Array("USABC1234567".utf8) { t.writeBits(UInt64(byte), 8) }
        t.writeBit(1) // audio
        t.writeBit(0) // no pre-emphasis
        writeZeroBits(110, into: &t)
        t.writeBits(1, 8) // 1 index point
        t.writeBitsWide(0, 64) // index offset
        t.writeBits(1, 8) // index number
        t.writeBits(0, 24) // reserved
        t.alignToByte()
        body.append(contentsOf: t.bytes)

        let blocks = try readBlocks(wireBlock(body, type: 5, isLast: true))
        guard case .cueSheet(let cs) = blocks[0] else {
            Issue.record("not cuesheet"); return
        }
        #expect(cs.catalogNumber == "CATALOG")
        #expect(cs.isCDDA)
        #expect(cs.tracks.count == 1)
        #expect(cs.tracks[0].number == 1)
        #expect(cs.tracks[0].isrc == "USABC1234567")
        #expect(cs.tracks[0].isAudio)
        #expect(cs.tracks[0].indexPoints.count == 1)
        #expect(cs.tracks[0].indexPoints[0].number == 1)
    }

    @Test func forbiddenMetadataType127Rejected() throws {
        var w = BitWriter()
        w.writeBit(1)
        w.writeBits(127, 7)
        w.writeBits(0, 24)
        #expect(throws: FLACError.forbiddenPattern("metadata type 127")) {
            _ = try readBlocks(w.bytes)
        }
    }

    @Test func declaredHugeLengthsAreRefusedNotAllocated() throws {
        // A VORBIS_COMMENT header claiming a 16 MiB body with no bytes behind
        // it must throw truncation, not attempt a 16 MiB allocation.
        var w = BitWriter()
        w.writeBit(1)
        w.writeBits(4, 7)
        w.writeBits(0xFF_FFFF, 24)
        #expect(throws: FLACError.self) {
            var r = BitReader(InMemorySource(w.bytes))
            _ = try MetadataReader.readAll(from: &r)
        }
    }

    @Test func multipleBlocksRespectLastFlag() throws {
        let bytes = wireBlock([], type: 1, isLast: false)
            + wireBlock([0x01], type: 1, isLast: true)
            + wireBlock([], type: 1, isLast: true)
        // The third block must be ignored (last flag already seen).
        let blocks = try readBlocks(bytes)
        #expect(blocks.count == 2)
        #expect(blocks == [.padding(byteCount: 0), .padding(byteCount: 1)])
    }

    func le32(_ value: UInt32) -> [UInt8] {
        [UInt8(value & 0xFF), UInt8((value >> 8) & 0xFF), UInt8((value >> 16) & 0xFF), UInt8((value >> 24) & 0xFF)]
    }

    func be32(_ value: UInt32) -> [UInt8] {
        [UInt8((value >> 24) & 0xFF), UInt8((value >> 16) & 0xFF), UInt8((value >> 8) & 0xFF), UInt8(value & 0xFF)]
    }

    func be64(_ value: UInt64) -> [UInt8] {
        var out = [UInt8]()
        for shift in stride(from: 56, through: 0, by: -8) {
            out.append(UInt8((value >> UInt64(shift)) & 0xFF))
        }
        return out
    }

    /// Writes `count` zero bits in ≤57-bit chunks (the writer's per-call cap).
    func writeZeroBits(_ count: Int, into w: inout BitWriter) {
        var remaining = count
        while remaining > 0 {
            let chunk = Swift.min(remaining, 57)
            w.writeBits(0, chunk)
            remaining -= chunk
        }
    }
}
