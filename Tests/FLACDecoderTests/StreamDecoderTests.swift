// SPDX-License-Identifier: LGPL-3.0-or-later
import Testing
@testable import FLACDecoder
@testable import FLACModel
@testable import FLACPrimitives

@Suite struct StreamDecoderTests {

    static let zeroMD5 = [UInt8](repeating: 0, count: 16)

    func decodeAll(_ bytes: [UInt8]) throws -> (decoder: FLACStreamDecoder<InMemorySource>, pcm: [[Int32]]) {
        var decoder = try FLACStreamDecoder(source: InMemorySource(bytes))
        var pcm = [[Int32]](repeating: [], count: decoder.streamInfo.channelCount)
        while let block = try decoder.nextBlock() {
            for channel in 0..<pcm.count {
                pcm[channel].append(contentsOf: block.channels[channel])
            }
        }
        return (decoder, pcm)
    }

    func ramp(_ start: Int32, _ count: Int, step: Int32 = 3) -> [Int32] {
        (0..<count).map { start + Int32($0) * step }
    }

    // MARK: - Whole-stream round trips

    @Test func monoMultiFrameFixedBlock() throws {
        // Frame 0: block 192 (common code), frame 1: block 192, frame 2:
        // short block 100 (uncommon 8-bit) — the last-frame exception.
        let f0 = ramp(0, 192)
        let f1 = ramp(-300, 192)
        let f2 = ramp(100, 100)
        let bytes = TestStream.makeStream(
            minBlockSize: 192, maxBlockSize: 192,
            sampleRate: 44100, channelCount: 1, bitDepth: 16,
            totalSamples: 484, md5: Self.zeroMD5,
            frames: [
                .init(frameNumber: 0, blockSize: 192, channelCode: 0b0000,
                      subframes: [(f0, 16)], modes: [.fixed2], bitDepth: 16),
                .init(frameNumber: 1, blockSize: 192, channelCode: 0b0000,
                      subframes: [(f1, 16)], modes: [.fixed2], bitDepth: 16),
                .init(frameNumber: 2, blockSize: 100, channelCode: 0b0000,
                      subframes: [(f2, 16)], modes: [.fixed2], bitDepth: 16),
            ]
        )
        let (decoder, pcm) = try decodeAll(bytes)
        #expect(pcm == [f0 + f1 + f2])
        #expect(decoder.isAtEnd)
        #expect(decoder.md5Verified == nil) // all-zero MD5 = unknown
        // Subsequent calls return nil, not an error.
        var d = decoder
        #expect(try d.nextBlock() == nil)
    }

    @Test func midSideParityFullScale() throws {
        // Spec XIV.2's hardest case: L = 32767, R = −32768. side needs 17 bits.
        let L: [Int32] = (0..<16).map { $0 % 2 == 0 ? 32767 : -32768 }
        let R: [Int32] = (0..<16).map { $0 % 2 == 0 ? -32768 : 32767 }
        let mid = L.indices.map { Int32((Int64(L[$0]) + Int64(R[$0])) >> 1) }
        let side = L.indices.map { Int32(Int64(L[$0]) - Int64(R[$0])) }
        let bytes = TestStream.makeStream(
            minBlockSize: 16, maxBlockSize: 16,
            sampleRate: 44100, channelCount: 2, bitDepth: 16,
            totalSamples: 16, md5: Self.zeroMD5,
            frames: [
                .init(frameNumber: 0, blockSize: 16, channelCode: 0b1010,
                      subframes: [(mid, 16), (side, 17)], modes: [.verbatim, .verbatim],
                      bitDepth: 16),
            ]
        )
        let (_, pcm) = try decodeAll(bytes)
        #expect(pcm == [L, R])
    }

    @Test func leftSideAndSideRightDecode() throws {
        let L: [Int32] = [100, 101, 102, 103, 104]
        let R: [Int32] = [50, 49, 48, 47, 46]
        let side = L.indices.map { Int32(Int64(L[$0]) - Int64(R[$0])) }
        // Left-side: subframe 0 = L, subframe 1 = side.
        let lsBytes = TestStream.makeStream(
            minBlockSize: 16, maxBlockSize: 16,
            sampleRate: 44100, channelCount: 2, bitDepth: 16,
            totalSamples: 5, md5: Self.zeroMD5,
            frames: [
                .init(frameNumber: 0, blockSize: 5, channelCode: 0b1000,
                      subframes: [(L, 16), (side, 17)], modes: [.verbatim, .verbatim],
                      bitDepth: 16),
            ]
        )
        let (_, ls) = try decodeAll(lsBytes)
        #expect(ls == [L, R])
        // Side-right: subframe 0 = side, subframe 1 = R.
        let srBytes = TestStream.makeStream(
            minBlockSize: 16, maxBlockSize: 16,
            sampleRate: 44100, channelCount: 2, bitDepth: 16,
            totalSamples: 5, md5: Self.zeroMD5,
            frames: [
                .init(frameNumber: 0, blockSize: 5, channelCode: 0b1001,
                      subframes: [(side, 17), (R, 16)], modes: [.verbatim, .verbatim],
                      bitDepth: 16),
            ]
        )
        let (_, sr) = try decodeAll(srBytes)
        #expect(sr == [L, R])
    }

    @Test func constantSilenceAndMultiChannel() throws {
        // 3 channels of silence → constant subframes; 8-bit depth.
        let zero = [Int32](repeating: 0, count: 64)
        let bytes = TestStream.makeStream(
            minBlockSize: 64, maxBlockSize: 64,
            sampleRate: 44100, channelCount: 3, bitDepth: 8,
            totalSamples: 64, md5: Self.zeroMD5,
            frames: [
                .init(frameNumber: 0, blockSize: 64, channelCode: 0b0010,
                      subframes: [(zero, 8), (zero, 8), (zero, 8)],
                      modes: [.auto, .auto, .auto], bitDepth: 8),
            ]
        )
        let (decoder, pcm) = try decodeAll(bytes)
        #expect(decoder.streamInfo.channelCount == 3)
        #expect(pcm == [zero, zero, zero])
    }

    // MARK: - Variable block size (sample-number coded frames)

    @Test func variableBlockSizeDecodesWithSampleNumbers() throws {
        // Frames of different sizes (common and uncommon block-size codes)
        // with the coded number carrying each frame's first-sample number
        // (RFC 9639 §9.1.5).
        let f0 = ramp(0, 192)
        let f1 = ramp(-300, 512)
        let f2 = ramp(100, 100)
        let f3 = ramp(5000, 4096)
        let bytes = TestStream.makeStream(
            minBlockSize: 100, maxBlockSize: 4096,
            sampleRate: 44100, channelCount: 1, bitDepth: 16,
            totalSamples: 4900, md5: Self.zeroMD5,
            frames: [
                .init(frameNumber: 0, blockSize: 192, channelCode: 0b0000,
                      subframes: [(f0, 16)], modes: [.fixed2], bitDepth: 16,
                      sampleNumber: 0),
                .init(frameNumber: 1, blockSize: 512, channelCode: 0b0000,
                      subframes: [(f1, 16)], modes: [.fixed2], bitDepth: 16,
                      sampleNumber: 192),
                .init(frameNumber: 2, blockSize: 100, channelCode: 0b0000,
                      subframes: [(f2, 16)], modes: [.fixed2], bitDepth: 16,
                      sampleNumber: 704),
                .init(frameNumber: 3, blockSize: 4096, channelCode: 0b0000,
                      subframes: [(f3, 16)], modes: [.fixed2], bitDepth: 16,
                      sampleNumber: 804),
            ]
        )
        let (decoder, pcm) = try decodeAll(bytes)
        #expect(pcm == [f0 + f1 + f2 + f3])
        #expect(decoder.isAtEnd)
    }

    @Test func variableBlockSizeSampleNumberMismatchRejected() throws {
        // The second frame claims first sample 100 but the first frame had
        // 192 samples: the expected sample number is 192.
        let f = ramp(0, 16)
        let bytes = TestStream.makeStream(
            minBlockSize: 16, maxBlockSize: 16,
            sampleRate: 44100, channelCount: 1, bitDepth: 16,
            totalSamples: 32, md5: Self.zeroMD5,
            frames: [
                .init(frameNumber: 0, blockSize: 16, channelCode: 0b0000,
                      subframes: [(f, 16)], modes: [.verbatim], bitDepth: 16,
                      sampleNumber: 0),
                .init(frameNumber: 1, blockSize: 16, channelCode: 0b0000,
                      subframes: [(f, 16)], modes: [.verbatim], bitDepth: 16,
                      sampleNumber: 100),
            ]
        )
        var decoder = try FLACStreamDecoder(source: InMemorySource(bytes))
        _ = try decoder.nextBlock()
        #expect(throws: FLACError.invalidFrameHeader("sample number 100 != expected 16")) {
            _ = try decoder.nextBlock()
        }
    }

    // MARK: - Validation and errors

    @Test func notFLACRejected() throws {
        #expect(throws: FLACError.notFLAC) {
            _ = try FLACStreamDecoder(source: InMemorySource([0x00, 0x01, 0x02, 0x03, 0x04]))
        }
        // A valid signature with no metadata behind it is a truncation, not a
        // signature mismatch.
        #expect(throws: FLACError.self) {
            _ = try FLACStreamDecoder(source: InMemorySource([0x66, 0x4C, 0x61, 0x43, 0x00]))
        }
        // An empty source is a truncation, not a signature mismatch.
        #expect(throws: FLACError.self) {
            _ = try FLACStreamDecoder(source: InMemorySource([UInt8]()))
        }
        // A truncated signature is a truncation error.
        #expect(throws: FLACError.self) {
            _ = try FLACStreamDecoder(source: InMemorySource([0x66, 0x4C]))
        }
    }

    @Test func streamInfoMustBeFirstAndUnique() throws {
        // First block not STREAMINFO (a padding block instead).
        var w = BitWriter()
        w.writeBit(1) // last
        w.writeBits(1, 7) // PADDING
        w.writeBits(0, 24) // length 0
        let bytes = [0x66, 0x4C, 0x61, 0x43] + w.bytes
        #expect(throws: FLACError.invalidStreamInfo("STREAMINFO must be the first metadata block")) {
            _ = try FLACStreamDecoder(source: InMemorySource(bytes))
        }
        // Duplicate STREAMINFO: the first must not be the last block.
        func streamInfoBlock(last: UInt64) -> [UInt8] {
            var b = BitWriter()
            b.writeBit(last)
            b.writeBits(0, 7)
            b.writeBits(34, 24)
            b.writeBits(16, 16)
            b.writeBits(16, 16)
            b.writeBits(0, 24)
            b.writeBits(0, 24)
            b.writeBits(44100, 20)
            b.writeBits(0, 3)
            b.writeBits(15, 5)
            b.writeBits(0, 36)
            for _ in 0..<16 { b.writeBits(0, 8) }
            return b.bytes
        }
        let dup = [0x66, 0x4C, 0x61, 0x43] + streamInfoBlock(last: 0) + streamInfoBlock(last: 1)
        #expect(throws: FLACError.invalidStreamInfo("duplicate STREAMINFO block")) {
            _ = try FLACStreamDecoder(source: InMemorySource(dup))
        }
    }

    @Test func frameNumberMismatchRejected() throws {
        let f0 = ramp(0, 16)
        let bytes = TestStream.makeStream(
            minBlockSize: 16, maxBlockSize: 16,
            sampleRate: 44100, channelCount: 1, bitDepth: 16,
            totalSamples: 32, md5: Self.zeroMD5,
            frames: [
                .init(frameNumber: 0, blockSize: 16, channelCode: 0b0000,
                      subframes: [(f0, 16)], modes: [.verbatim], bitDepth: 16),
                .init(frameNumber: 2, blockSize: 16, channelCode: 0b0000,
                      subframes: [(f0, 16)], modes: [.verbatim], bitDepth: 16),
            ]
        )
        var decoder = try FLACStreamDecoder(source: InMemorySource(bytes))
        _ = try decoder.nextBlock()
        #expect(throws: FLACError.invalidFrameHeader("frame number 2 != expected 1")) {
            _ = try decoder.nextBlock()
        }
    }

    @Test func crcMismatchesAreTyped() throws {
        let f0 = ramp(0, 16)
        func build() -> [UInt8] {
            TestStream.makeStream(
                minBlockSize: 16, maxBlockSize: 16,
                sampleRate: 44100, channelCount: 1, bitDepth: 16,
                totalSamples: 16, md5: Self.zeroMD5,
                frames: [
                    .init(frameNumber: 0, blockSize: 16, channelCode: 0b0000,
                          subframes: [(f0, 16)], modes: [.verbatim], bitDepth: 16),
                ]
            )
        }
        // Flip a bit in the frame-header CRC-8 byte. The stream is
        // [fLaC(4)][STREAMINFO block: 4-byte header + 34-byte body], so the
        // frame starts at 42 and its 7-byte header ends with the CRC at 48.
        var headerCorrupt = build()
        headerCorrupt[42 + 6] ^= 0x01
        var d1 = try FLACStreamDecoder(source: InMemorySource(headerCorrupt))
        #expect(throws: FLACError.crcMismatch(kind: .header8)) {
            _ = try d1.nextBlock()
        }
        // Flip a bit inside a verbatim sample: parse succeeds, footer CRC fails.
        var footerCorrupt = build()
        footerCorrupt[footerCorrupt.count - 3] ^= 0x01
        var d2 = try FLACStreamDecoder(source: InMemorySource(footerCorrupt))
        #expect(throws: FLACError.crcMismatch(kind: .footer16)) {
            _ = try d2.nextBlock()
        }
    }

    @Test func truncatedStreamThrows() throws {
        let f0 = ramp(0, 64)
        let bytes = TestStream.makeStream(
            minBlockSize: 64, maxBlockSize: 64,
            sampleRate: 44100, channelCount: 1, bitDepth: 16,
            totalSamples: 128, md5: Self.zeroMD5,
            frames: [
                .init(frameNumber: 0, blockSize: 64, channelCode: 0b0000,
                      subframes: [(f0, 16)], modes: [.verbatim], bitDepth: 16),
                .init(frameNumber: 1, blockSize: 64, channelCode: 0b0000,
                      subframes: [(f0, 16)], modes: [.verbatim], bitDepth: 16),
            ]
        )
        // Cut mid-frame: must throw, not silently end.
        let cut = Array(bytes.prefix(bytes.count - 3))
        var decoder = try FLACStreamDecoder(source: InMemorySource(cut))
        _ = try decoder.nextBlock()
        #expect(throws: FLACError.self) {
            _ = try decoder.nextBlock()
        }
    }

    @Test func residualOutOfRangeRejectedOnDecode() throws {
        // A fixed-order-2 subframe whose reconstruction exceeds the declared
        // 16-bit depth. The CRCs are valid, so the depth check must fire.
        let samples: [Int32] = [0, 0, 50_000]
        let bytes = TestStream.makeStream(
            minBlockSize: 16, maxBlockSize: 16,
            sampleRate: 44100, channelCount: 1, bitDepth: 16,
            totalSamples: 3, md5: Self.zeroMD5,
            frames: [
                .init(frameNumber: 0, blockSize: 3, channelCode: 0b0000,
                      subframes: [(samples, 16)], modes: [.fixed2], bitDepth: 16),
            ]
        )
        var decoder = try FLACStreamDecoder(source: InMemorySource(bytes))
        #expect(throws: FLACError.residualOutOfRange) {
            _ = try decoder.nextBlock()
        }
    }

    @Test func nonAudioRateZeroStreamDecodes() throws {
        // A rate-0 (non-audio) stream decodes to its integer samples without
        // treating the rate as an error (spec XV.1).
        let samples: [Int32] = [1, 2, 3, 4, 5, 6, 7, 8]
        let bytes = TestStream.makeStream(
            minBlockSize: 16, maxBlockSize: 16,
            sampleRate: 0, channelCount: 1, bitDepth: 16,
            totalSamples: 8, md5: Self.zeroMD5,
            frames: [
                .init(frameNumber: 0, blockSize: 8, channelCode: 0b0000,
                      subframes: [(samples, 16)], modes: [.verbatim], bitDepth: 16,
                      rateCode: 0b0000),
            ]
        )
        var decoder = try FLACStreamDecoder(source: InMemorySource(bytes))
        #expect(decoder.streamInfo.sampleRate == 0)
        let block = try #require(try decoder.nextBlock())
        #expect(block.channels[0] == samples)
        #expect(block.format.sampleRate == 0)
    }

    @Test func md5VerificationMatchesWhenEnabledAndDisabled() throws {
        let samples = ramp(0, 16)
        var md5 = MD5()
        md5AppendPlanar([samples], bitDepth: 16, into: &md5)
        let digest = md5.finalize()
        let bytes = TestStream.makeStream(
            minBlockSize: 16, maxBlockSize: 16,
            sampleRate: 44100, channelCount: 1, bitDepth: 16,
            totalSamples: 16, md5: digest,
            frames: [
                .init(frameNumber: 0, blockSize: 16, channelCode: 0b0000,
                      subframes: [(samples, 16)], modes: [.verbatim], bitDepth: 16),
            ]
        )
        // On by default: verified.
        var decoder = try FLACStreamDecoder(source: InMemorySource(bytes))
        while try decoder.nextBlock() != nil {}
        #expect(decoder.md5Verified == true)
        // Disabled: nil, never checked.
        var noVerify = try FLACStreamDecoder(source: InMemorySource(bytes), verifyMD5: false)
        while try noVerify.nextBlock() != nil {}
        #expect(noVerify.md5Verified == nil)
    }
}
