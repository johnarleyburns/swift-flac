// SPDX-License-Identifier: LGPL-3.0-or-later
import Testing
@testable import FLACModel

@Suite struct ModelValueTests {

    @Test func vorbisCommentCaseInsensitiveLookup() {
        var vc = VorbisComment(vendor: "SwiftFlac 1.0")
        vc.set("TITLE", "Chapter 1")
        vc.set("title", "Chapter 2") // replaces in place
        #expect(vc.get("TITLE") == "Chapter 2")
        #expect(vc.get("TiTlE") == "Chapter 2")
        #expect(vc.get("ARTIST") == nil)
        #expect(vc.fields.count == 1)
        // Replacement keeps the originally-set name; only the value changes.
        #expect(vc.fields[0].name == "TITLE")
        #expect(vc.fields[0].value == "Chapter 2")
    }

    @Test func vorbisCommentPreservesInsertionOrder() {
        var vc = VorbisComment(vendor: "v")
        vc.set("B", "2")
        vc.set("A", "1")
        vc.set("C", "3")
        #expect(vc.fields.map(\.name) == ["B", "A", "C"])
        vc.set("a", "9")
        #expect(vc.fields.map(\.name) == ["B", "A", "C"])
        #expect(vc.fields[1].value == "9")
    }

    @Test func seekPointPlaceholder() {
        let p = SeekPoint.placeholder
        #expect(p.isPlaceholder)
        let real = SeekPoint(sampleNumber: 0, byteOffset: 0, frameSamples: 4096)
        #expect(!real.isPlaceholder)
    }

    @Test func streamInfoEquatable() {
        let a = StreamInfo(
            minBlockSize: 4096, maxBlockSize: 4096,
            minFrameSize: 0, maxFrameSize: 0,
            sampleRate: 44100, channelCount: 2, bitDepth: 16,
            totalSamples: 441000, md5: Array(repeating: 0, count: 16)
        )
        #expect(a == a)
        var b = a
        b.totalSamples = 1
        #expect(a != b)
    }

    @Test func pcmBlockFrameCount() {
        let fmt = FLACStreamFormat(sampleRate: 44100, channelCount: 2, bitDepth: 16)
        let block = PCMBlock(format: fmt, channels: [[1, 2, 3], [4, 5, 6]])
        #expect(block.frameCount == 3)
    }

    @Test func metadataBlockBodyLengths() {
        #expect(MetadataBlock.streamInfo(StreamInfo(
            minBlockSize: 4096, maxBlockSize: 4096,
            minFrameSize: 0, maxFrameSize: 0,
            sampleRate: 44100, channelCount: 2, bitDepth: 16,
            totalSamples: 0, md5: Array(repeating: 0, count: 16)
        )).bodyLength == 34)
        #expect(MetadataBlock.padding(byteCount: 8192).bodyLength == 8192)
        #expect(MetadataBlock.application(id: 0x1234, data: [1, 2]).bodyLength == 6)
        #expect(MetadataBlock.seekTable(SeekTable(points: [.placeholder, .placeholder])).bodyLength == 36)
        #expect(MetadataBlock.reserved(type: 7, data: [1]).bodyLength == 1)
    }

    @Test func picturePreservesRawType() {
        let pic = Picture(
            type: 21, mediaType: "image/png", description: "",
            width: 0, height: 0, colorDepth: 0, colorsUsed: 0,
            data: [1, 2, 3]
        )
        #expect(pic.kind == nil) // 21 is reserved, preserved opaquely
        #expect(MetadataBlock.picture(pic).bodyLength == 4 + 4 + 9 + 4 + 0 + 16 + 4 + 3) // "image/png" = 9 bytes
    }

    @Test func flacErrorEquatable() {
        // Distinct cases compare unequal even with identical payloads.
        #expect(FLACError.invalidStreamInfo("x") != FLACError.invalidFrameHeader("x"))
        #expect(FLACError.unsupported("x") != FLACError.invalidStreamInfo("x"))
        // Same case with same payload compares equal.
        #expect(FLACError.truncated(expected: 8, got: 0) == FLACError.truncated(expected: 8, got: 0))
        #expect(FLACError.truncated(expected: 8, got: 0) != FLACError.truncated(expected: 8, got: 1))
        // CRC kind participates in equality.
        #expect(FLACError.crcMismatch(kind: .header8) == .crcMismatch(kind: .header8))
        #expect(FLACError.crcMismatch(kind: .header8) != .crcMismatch(kind: .footer16))
    }

    @Test func channelAssignmentShapes() {
        #expect(ChannelAssignment.mono.channelCount == 1)
        #expect(ChannelAssignment.independent(channelCount: 6).channelCount == 6)
        #expect(ChannelAssignment.leftSide.sideChannelIndex == 1)
        #expect(ChannelAssignment.sideRight.sideChannelIndex == 0)
        #expect(ChannelAssignment.midSide.sideChannelIndex == 1)
        #expect(ChannelAssignment.mono.sideChannelIndex == nil)
    }
}
