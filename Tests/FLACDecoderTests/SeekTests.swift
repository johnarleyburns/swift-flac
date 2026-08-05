// SPDX-License-Identifier: LGPL-3.0-or-later
//
// Spec §44 (`seekLandsOnExactSample`) and §23.4: the seekable decoder must
// land exactly on the target sample — via seek-table binary search when a
// SEEKTABLE is present, and via seekless bisection when it is not — and
// `resync()` (spec Appendix I) must recover from a damaged frame.

import Testing
@testable import FLACDecoder
@testable import FLACModel
@testable import FLACPrimitives

@Suite struct SeekTests {

    // MARK: - Helpers

    func ramp(_ start: Int32, _ count: Int, step: Int32 = 3) -> [Int32] {
        (0..<count).map { start + Int32($0) * step }
    }

    /// Chunks `pcm` into `blockSize`-sized fixed-blocking frames (the final
    /// frame may be short), each coded with the fixed-order-2 predictor.
    func makeFrames(
        pcm: [Int32],
        blockSize: Int,
        bitDepth: Int = 16,
        sampleNumbers: Bool = false
    ) -> [TestStream.Frame] {
        var frames: [TestStream.Frame] = []
        var offset = 0
        var frameNumber: UInt64 = 0
        while offset < pcm.count {
            let size = min(blockSize, pcm.count - offset)
            let chunk = Array(pcm[offset..<(offset + size)])
            frames.append(TestStream.Frame(
                frameNumber: frameNumber,
                blockSize: size,
                channelCode: 0b0000,
                subframes: [(chunk, bitDepth)],
                modes: [.fixed2],
                bitDepth: bitDepth,
                sampleNumber: sampleNumbers ? UInt64(offset) : nil
            ))
            offset += size
            frameNumber += 1
        }
        return frames
    }

    /// A seek table with one point per `every` samples (spec §38.3): each
    /// point names the frame containing the target, its byte offset relative
    /// to the first frame header, and its sample count. Points are ascending
    /// and unique.
    func seekTable(
        every: Int64,
        frames: [TestStream.Frame],
        offsets: [Int64],
        totalSamples: Int64
    ) -> SeekTable {
        var points: [SeekPoint] = []
        var sample: Int64 = 0
        var nextTarget: Int64 = 0
        var lastSampleNumber: UInt64 = .max
        for (index, frame) in frames.enumerated() {
            let frameLast = sample + Int64(frame.blockSize) - 1
            while nextTarget <= frameLast, nextTarget < totalSamples {
                let first = UInt64(sample)
                if first != lastSampleNumber {
                    points.append(SeekPoint(
                        sampleNumber: first,
                        byteOffset: UInt64(offsets[index]),
                        frameSamples: UInt16(frame.blockSize)
                    ))
                    lastSampleNumber = first
                }
                nextTarget += every
            }
            sample = frameLast + 1
        }
        return SeekTable(points: points)
    }

    // MARK: - Seek-table seeking (spec §44)

    @Test func seekLandsOnExactSample() throws {
        // A 32-bit ramp whose value encodes its index, a seek table every
        // 10,000 samples, and targets on frame edges and mid-frame: each
        // seeked block must begin exactly at the target sample.
        let count = 300_000
        let pcm: [Int32] = (0..<count).map(Int32.init)
        let frames = makeFrames(pcm: pcm, blockSize: 192, bitDepth: 32)
        let offsets = TestStream.frameOffsets(frames)
        let table = seekTable(
            every: 10_000, frames: frames, offsets: offsets, totalSamples: Int64(count)
        )
        let bytes = TestStream.makeStream(
            minBlockSize: 192, maxBlockSize: 192,
            sampleRate: 44100, channelCount: 1, bitDepth: 32,
            totalSamples: Int64(count), md5: [UInt8](repeating: 0, count: 16),
            frames: frames, seekTable: table
        )

        var decoder = try FLACSeekableDecoder(source: InMemorySource(bytes))
        for target: Int64 in [0, 9999, 10_000, 123_456, 299_999] {
            try decoder.seek(toSample: target)
            let block = try #require(try decoder.nextBlock())
            #expect(block.channels[0].first == pcm[Int(target)], "target \(target)")
        }
    }

    @Test func seekTablePathIsByteExactAndBounded() throws {
        // A 16-bit sawtooth: seek from the very first point (no forward scan)
        // and from mid-file points; the block after the seek must start at
        // the target and the remaining samples must continue the signal.
        let count = 120_000
        let pcm: [Int32] = (0..<count).map { Int32($0 % 1000) - 500 }
        let frames = makeFrames(pcm: pcm, blockSize: 4096, bitDepth: 16)
        let offsets = TestStream.frameOffsets(frames)
        let table = seekTable(
            every: 50_000, frames: frames, offsets: offsets, totalSamples: Int64(count)
        )
        let bytes = TestStream.makeStream(
            minBlockSize: 4096, maxBlockSize: 4096,
            sampleRate: 44100, channelCount: 1, bitDepth: 16,
            totalSamples: Int64(count), md5: [UInt8](repeating: 0, count: 16),
            frames: frames, seekTable: table
        )

        var decoder = try FLACSeekableDecoder(source: InMemorySource(bytes))
        for target: Int64 in [0, 60_000, 119_999] {
            try decoder.seek(toSample: target)
            let block = try #require(try decoder.nextBlock())
            #expect(block.channels[0].first == pcm[Int(target)])
        }
    }

    // MARK: - Seekless bisection (no seek table)

    @Test func seeklessBisectionLandsOnExactSample() throws {
        // The same 300k-sample ramp without a seek table: bisection on the
        // coded number must land exactly as well.
        let count = 300_000
        let pcm: [Int32] = (0..<count).map(Int32.init)
        let frames = makeFrames(pcm: pcm, blockSize: 192, bitDepth: 32)
        let bytes = TestStream.makeStream(
            minBlockSize: 192, maxBlockSize: 192,
            sampleRate: 44100, channelCount: 1, bitDepth: 32,
            totalSamples: Int64(count), md5: [UInt8](repeating: 0, count: 16),
            frames: frames
        )

        var decoder = try FLACSeekableDecoder(source: InMemorySource(bytes))
        for target: Int64 in [0, 1, 9999, 10_000, 123_456, 299_999] {
            try decoder.seek(toSample: target)
            let block = try #require(try decoder.nextBlock())
            #expect(block.channels[0].first == pcm[Int(target)], "target \(target)")
        }
    }

    // MARK: - Variable-blocking seeking

    @Test func seekLandsOnExactSampleInVariableBlockingStream() throws {
        // Frames of widely different sizes, sample-number coded: a seek must
        // land mid-frame and at frame boundaries alike.
        let blockSizes = [192, 512, 100, 4096, 256, 8192, 150]
        var pcm = [Int32]()
        var frames: [TestStream.Frame] = []
        var offset = 0
        for (index, size) in blockSizes.enumerated() {
            let chunk = (0..<size).map { Int32(offset + $0) }
            pcm.append(contentsOf: chunk)
            frames.append(TestStream.Frame(
                frameNumber: UInt64(index),
                blockSize: size,
                channelCode: 0b0000,
                subframes: [(chunk, 32)],
                modes: [.fixed2],
                bitDepth: 32,
                sampleNumber: UInt64(offset)
            ))
            offset += size
        }
        let offsets = TestStream.frameOffsets(frames)
        let table = seekTable(
            every: 1000, frames: frames, offsets: offsets, totalSamples: Int64(pcm.count)
        )
        let bytes = TestStream.makeStream(
            minBlockSize: 100, maxBlockSize: 8192,
            sampleRate: 44100, channelCount: 1, bitDepth: 32,
            totalSamples: Int64(pcm.count), md5: [UInt8](repeating: 0, count: 16),
            frames: frames, seekTable: table
        )

        var decoder = try FLACSeekableDecoder(source: InMemorySource(bytes))
        // Targets: block edge (192), mid-frame (400), exact coded number
        // (192 + 512 = 704), inside a short frame, last sample.
        for target: Int64 in [0, 192, 400, 704, 900, 10_000, 10_301] {
            try decoder.seek(toSample: target)
            let block = try #require(try decoder.nextBlock())
            #expect(block.channels[0].first == pcm[Int(target)], "target \(target)")
        }
    }

    @Test func seekToEndAndOutOfRangeAreRejected() throws {
        let count = 4096
        let pcm: [Int32] = (0..<count).map { Int32($0 % 1000) - 500 }
        let frames = makeFrames(pcm: pcm, blockSize: 4096, bitDepth: 16)
        let bytes = TestStream.makeStream(
            minBlockSize: 4096, maxBlockSize: 4096,
            sampleRate: 44100, channelCount: 1, bitDepth: 16,
            totalSamples: Int64(count), md5: [UInt8](repeating: 0, count: 16),
            frames: frames
        )
        var decoder = try FLACSeekableDecoder(source: InMemorySource(bytes))
        #expect(throws: FLACError.seekOutOfRange) {
            try decoder.seek(toSample: -1)
        }
        #expect(throws: FLACError.seekOutOfRange) {
            try decoder.seek(toSample: Int64(count)) // at/past the end
        }
        // An unknown total sample count (STREAMINFO totalSamples = 0) cannot
        // pre-reject; the seek must still terminate with the same error.
        var unknown = try FLACSeekableDecoder(
            source: InMemorySource(TestStream.makeStream(
                minBlockSize: 4096, maxBlockSize: 4096,
                sampleRate: 44100, channelCount: 1, bitDepth: 16,
                totalSamples: 0, md5: [UInt8](repeating: 0, count: 16),
                frames: frames
            ))
        )
        #expect(throws: FLACError.seekOutOfRange) {
            try unknown.seek(toSample: 1_000_000)
        }
    }

    @Test func sequentialSeeksMoveForwardAndBackward() throws {
        let count = 100_000
        let pcm: [Int32] = (0..<count).map(Int32.init)
        let frames = makeFrames(pcm: pcm, blockSize: 512, bitDepth: 32)
        let bytes = TestStream.makeStream(
            minBlockSize: 512, maxBlockSize: 512,
            sampleRate: 44100, channelCount: 1, bitDepth: 32,
            totalSamples: Int64(count), md5: [UInt8](repeating: 0, count: 16),
            frames: frames
        )
        var decoder = try FLACSeekableDecoder(source: InMemorySource(bytes))
        for target: Int64 in [80_000, 0, 50_000, 99_999, 10_000] {
            try decoder.seek(toSample: target)
            let block = try #require(try decoder.nextBlock())
            #expect(block.channels[0].first == pcm[Int(target)], "target \(target)")
        }
    }

    // MARK: - MD5 semantics after seeking

    @Test func md5VerifiesOnlyForUnseekedFullDecode() throws {
        let samples = ramp(0, 1024)
        var md5 = MD5()
        md5AppendPlanar([samples], bitDepth: 16, into: &md5)
        let digest = md5.finalize()
        let frames = makeFrames(pcm: samples, blockSize: 256, bitDepth: 16)
        let bytes = TestStream.makeStream(
            minBlockSize: 256, maxBlockSize: 256,
            sampleRate: 44100, channelCount: 1, bitDepth: 16,
            totalSamples: 1024, md5: digest,
            frames: frames
        )
        // Whole-stream decode from the start: verified.
        var whole = try FLACSeekableDecoder(source: InMemorySource(bytes))
        while try whole.nextBlock() != nil {}
        #expect(whole.md5Verified == true)
        // Decoding after a seek to sample 0: the digest no longer covers the
        // whole stream, so verification is disabled, not failed.
        var seeked = try FLACSeekableDecoder(source: InMemorySource(bytes))
        try seeked.seek(toSample: 0)
        while try seeked.nextBlock() != nil {}
        #expect(seeked.md5Verified == nil)
    }

    // MARK: - Resync (spec Appendix I)

    /// Builds a three-frame 16-bit stream and the absolute byte offsets of
    /// its frames.
    func threeFrameStream() throws -> (bytes: [UInt8], offsets: [Int64], frames: [[Int32]]) {
        let framesData = [ramp(0, 192), ramp(1000, 192), ramp(2000, 192)]
        let frames = framesData.enumerated().map { index, samples in
            TestStream.Frame(
                frameNumber: UInt64(index),
                blockSize: 192,
                channelCode: 0b0000,
                subframes: [(samples, 16)],
                modes: [.fixed2],
                bitDepth: 16
            )
        }
        let headerSize = 42 // fLaC(4) + STREAMINFO block header(4) + body(34)
        let offsets = TestStream.frameOffsets(frames).map { $0 + Int64(headerSize) }
        let bytes = TestStream.makeStream(
            minBlockSize: 192, maxBlockSize: 192,
            sampleRate: 44100, channelCount: 1, bitDepth: 16,
            totalSamples: 576, md5: [UInt8](repeating: 0, count: 16),
            frames: frames
        )
        return (bytes, offsets, framesData)
    }

    @Test func resyncAfterFooterCorruptionContinuesFromNextFrame() throws {
        let (bytes, offsets, framesData) = try threeFrameStream()
        // Flip a bit inside frame 1's body (second warmup sample): the frame
        // still parses, so the footer CRC-16 rejects it.
        var damaged = bytes
        damaged[Int(offsets[1]) + 7] ^= 0x04

        var decoder = try FLACSeekableDecoder(source: InMemorySource(damaged))
        let block0 = try #require(try decoder.nextBlock())
        #expect(block0.channels[0] == framesData[0])
        #expect(throws: FLACError.crcMismatch(kind: .footer16)) {
            _ = try decoder.nextBlock()
        }
        #expect(try decoder.resync())
        let block2 = try #require(try decoder.nextBlock())
        #expect(block2.channels[0] == framesData[2])
        #expect(try decoder.nextBlock() == nil)
        #expect(decoder.isAtEnd)
        // The resync'd decode skipped audio, so MD5 cannot verify.
        #expect(decoder.md5Verified == nil)
    }

    @Test func resyncAfterHeaderCorruptionContinuesFromNextFrame() throws {
        let (bytes, offsets, framesData) = try threeFrameStream()
        // Flip a bit in frame 1's header CRC-8 byte.
        var damaged = bytes
        damaged[Int(offsets[1]) + 5] ^= 0x01

        var decoder = try FLACSeekableDecoder(source: InMemorySource(damaged))
        _ = try #require(try decoder.nextBlock())
        #expect(throws: FLACError.crcMismatch(kind: .header8)) {
            _ = try decoder.nextBlock()
        }
        #expect(try decoder.resync())
        let block2 = try #require(try decoder.nextBlock())
        #expect(block2.channels[0] == framesData[2])
    }

    @Test func resyncReturnsFalseWhenNoFurtherFramesExist() throws {
        let (bytes, offsets, _) = try threeFrameStream()
        // Corrupt the LAST frame: there is nothing left to resync to.
        var damaged = bytes
        damaged[Int(offsets[2]) + 7] ^= 0x04

        var decoder = try FLACSeekableDecoder(source: InMemorySource(damaged))
        _ = try decoder.nextBlock() // frame 0
        _ = try decoder.nextBlock() // frame 1 (undamaged)
        #expect(throws: FLACError.crcMismatch(kind: .footer16)) {
            _ = try decoder.nextBlock() // frame 2 (corrupt)
        }
        #expect(try decoder.resync() == false)
    }

    @Test func resyncPreservesDecodeContinuity() throws {
        // After resyncing, the remaining frames decode normally and the
        // concatenated audio (frame 0 + frames 2...4) is exact.
        let allFrames = [ramp(0, 192), ramp(1000, 192), ramp(2000, 192),
                         ramp(3000, 192), ramp(4000, 192)]
        let frames = allFrames.enumerated().map { index, samples in
            TestStream.Frame(
                frameNumber: UInt64(index),
                blockSize: 192,
                channelCode: 0b0000,
                subframes: [(samples, 16)],
                modes: [.fixed2],
                bitDepth: 16
            )
        }
        let offsets = TestStream.frameOffsets(frames).map { $0 + 42 }
        var bytes = TestStream.makeStream(
            minBlockSize: 192, maxBlockSize: 192,
            sampleRate: 44100, channelCount: 1, bitDepth: 16,
            totalSamples: 960, md5: [UInt8](repeating: 0, count: 16),
            frames: frames
        )
        bytes[Int(offsets[1]) + 7] ^= 0x04 // damage frame 1

        var decoder = try FLACSeekableDecoder(source: InMemorySource(bytes))
        var out = [Int32]()
        do {
            while let block = try decoder.nextBlock() {
                out.append(contentsOf: block.channels[0])
            }
        } catch is FLACError {
            // The strict decoder stops at the first CRC mismatch (no resync
            // called), so only frame 0 came out.
        }
        #expect(out == allFrames[0])

        // With resync, the tail (frames 2...4) continues decode.
        var recovered = try FLACSeekableDecoder(source: InMemorySource(bytes))
        _ = try recovered.nextBlock()
        #expect(throws: FLACError.crcMismatch(kind: .footer16)) {
            _ = try recovered.nextBlock()
        }
        #expect(try recovered.resync())
        var tail = [Int32]()
        while let block = try recovered.nextBlock() {
            tail.append(contentsOf: block.channels[0])
        }
        #expect(tail == allFrames[2] + allFrames[3] + allFrames[4])
    }
}
