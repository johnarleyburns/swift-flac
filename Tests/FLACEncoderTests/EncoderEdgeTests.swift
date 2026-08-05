// SPDX-License-Identifier: LGPL-3.0-or-later
//
// Encoder edge cases beyond the §44 matrix: metadata correctness (STREAMINFO,
// seek table, VORBIS_COMMENT, PICTURE, PADDING), the streaming (strategy A)
// and buffered (strategy B) write paths, determinism of the two paths, and
// typed validation errors (spec §26).

import Foundation
import Testing
@testable import FLACDecoder
@testable import FLACEncoder
@testable import FLACModel
@testable import FLACPrimitives

/// A non-seekable sink, forcing the encoder's buffered strategy.
struct PlainSink: ByteSink {
    var bytes: [UInt8] = []
    mutating func write(_ data: UnsafeRawBufferPointer) throws {
        bytes.append(contentsOf: data.bindMemory(to: UInt8.self))
    }
}

@Suite struct EncoderEdgeTests {

    func ramp(_ count: Int, depth: Int = 16, start: Int32 = 0) -> [Int32] {
        (0..<count).map { start + Int32($0) }
    }

    @Test func streamInfoCarriesFinalValues() throws {
        let pcm = [ramp(5000, start: -100)]
        let fmt = FLACStreamFormat(sampleRate: 44100, channelCount: 1, bitDepth: 16)
        var opts = FLACEncodeOptions(preset: .default)
        opts.blockSize = 192
        var sink = InMemorySink()
        try FLACStreamEncoder.encode(PCMBlock(format: fmt, channels: pcm), options: opts, to: &sink)

        var decoder = try FLACStreamDecoder(source: InMemorySource(sink.bytes))
        #expect(decoder.streamInfo.sampleRate == 44100)
        #expect(decoder.streamInfo.channelCount == 1)
        #expect(decoder.streamInfo.bitDepth == 16)
        #expect(decoder.streamInfo.minBlockSize == 192)
        #expect(decoder.streamInfo.maxBlockSize == 192)
        #expect(decoder.streamInfo.totalSamples == 5000)
        #expect(decoder.streamInfo.minFrameSize > 0)
        #expect(decoder.streamInfo.maxFrameSize >= decoder.streamInfo.minFrameSize)
        // 5000 = 26 × 192 + 8: the final short frame is allowed.
        var total = 0
        while let block = try decoder.nextBlock() { total += block.channels[0].count }
        #expect(total == 5000)
        #expect(decoder.md5Verified == true)
    }

    @Test func seekTableWrittenWithRealPointsAndPlaceholders() throws {
        let generated = TestSignals.generate(
            .ramp, format: .init(sampleRate: 8000, channelCount: 1, bitDepth: 16), frames: 100_000
        )
        let pcm = [generated[0]]
        let fmt = FLACStreamFormat(sampleRate: 8000, channelCount: 1, bitDepth: 16)
        var opts = FLACEncodeOptions(preset: .default)
        opts.seekTable = .everyNSamples(10_000)
        var sink = InMemorySink()
        try FLACStreamEncoder.encode(PCMBlock(format: fmt, channels: pcm), options: opts, to: &sink)

        var decoder = try FLACStreamDecoder(source: InMemorySource(sink.bytes))
        guard case .seekTable(let table)? = decoder.metadata.first(where: {
            if case .seekTable = $0 { return true }
            return false
        }) else {
            Issue.record("no seek table"); return
        }
        // 10 points, ascending and unique. Each point records the FIRST
        // SAMPLE OF ITS FRAME (spec §38.3), so the recorded sample numbers
        // are frame-aligned (8192 = frame 2's start, containing sample
        // 10_000), not the raw plan targets.
        let real = table.points.filter { !$0.isPlaceholder }
        #expect(real.count == 10)
        #expect(real[0].sampleNumber == 0)
        #expect(real[1].sampleNumber == 8192)
        #expect(real[9].sampleNumber == 86_016)
        #expect(real[0].byteOffset == 0)
        #expect(real.map(\.sampleNumber) == real.map(\.sampleNumber).sorted())
        #expect(Set(real.map(\.sampleNumber)).count == real.count)

        // The table must actually seek.
        var seeker = try FLACSeekableDecoder(source: InMemorySource(sink.bytes))
        try seeker.seek(toSample: 37_777)
        let block = try #require(try seeker.nextBlock())
        let first = try #require(block.channels[0].first)
        #expect(first == pcm[0][37_777])
    }

    @Test func vorbisCommentAndPictureRoundTrip() throws {
        var comment = VorbisComment(vendor: "SwiftFlac test")
        comment.set("title", "A test")
        comment.set("ARTIST", "Parso")
        let picture = Picture(
            type: 3, mediaType: "image/png", description: "cover",
            width: 2, height: 2, colorDepth: 24, colorsUsed: 0,
            data: [0x89, 0x50, 0x4E, 0x47]
        )
        let fmt = FLACStreamFormat(sampleRate: 44100, channelCount: 1, bitDepth: 16)
        var opts = FLACEncodeOptions(preset: .fastest)
        opts.seekTable = .none
        opts.vorbisComment = comment
        opts.pictures = [picture]
        opts.paddingBytes = 64
        var sink = InMemorySink()
        let pcm = [ramp(1024)]
        try FLACStreamEncoder.encode(PCMBlock(format: fmt, channels: pcm), options: opts, to: &sink)

        var decoder = try FLACStreamDecoder(source: InMemorySource(sink.bytes))
        guard case .vorbisComment(let parsed)? = decoder.metadata.first(where: {
            if case .vorbisComment = $0 { return true }
            return false
        }) else { Issue.record("no vorbis comment"); return }
        #expect(parsed.vendor == "SwiftFlac test")
        #expect(parsed.get("title") == "A test")
        #expect(parsed.get("artist") == "Parso") // case-insensitive lookup

        guard case .picture(let parsedPicture)? = decoder.metadata.first(where: {
            if case .picture = $0 { return true }
            return false
        }) else { Issue.record("no picture"); return }
        #expect(parsedPicture == picture)

        guard case .padding(let padding)? = decoder.metadata.last else {
            Issue.record("no padding block"); return
        }
        #expect(padding == 64)
    }

    @Test func streamingAndBufferedEncodeProduceIdenticalFiles() throws {
        // Strategy A (streaming, seekable sink) must byte-match strategy B
        // (buffered, plain sink) — determinism across write paths. A
        // `.pointCount` plan is used so both strategies reserve exactly the
        // same number of seek points.
        let fmt = FLACStreamFormat(sampleRate: 44100, channelCount: 2, bitDepth: 16)
        let pcm = TestSignals.generate(.sinMix, format: fmt, frames: 20_000)
        var opts = FLACEncodeOptions(preset: .default)
        opts.seekTable = .pointCount(5)

        var streaming = InMemorySink()
        var encoder = try FLACStreamEncoder(format: fmt, options: opts)
        try encoder.encode(PCMBlock(format: fmt, channels: pcm), to: &streaming)
        try encoder.finish(to: &streaming)

        var buffered = PlainSink()
        try FLACStreamEncoder.encode(PCMBlock(format: fmt, channels: pcm), options: opts, to: &buffered)

        #expect(streaming.bytes == buffered.bytes)
    }

    @Test func streamingEncodeDecodesExactly() throws {
        let fmt = FLACStreamFormat(sampleRate: 96000, channelCount: 2, bitDepth: 24)
        let pcm = TestSignals.generate(.realClip, format: fmt, frames: 50_000)
        var opts = FLACEncodeOptions(preset: .high)
        opts.seekTable = .pointCount(5)
        opts.paddingBytes = 0

        var sink = InMemorySink()
        var encoder = try FLACStreamEncoder(format: fmt, options: opts)
        // Feed in odd-sized chunks to exercise block assembly.
        var offset = 0
        while offset < pcm[0].count {
            let n = min(7777, pcm[0].count - offset)
            let chunk = pcm.map { Array($0[offset..<(offset + n)]) }
            try encoder.encode(PCMBlock(format: fmt, channels: chunk), to: &sink)
            offset += n
        }
        try encoder.finish(to: &sink)

        var decoder = try FLACStreamDecoder(source: InMemorySource(sink.bytes))
        var out = [[Int32]](repeating: [], count: 2)
        while let block = try decoder.nextBlock() {
            for c in 0..<2 { out[c].append(contentsOf: block.channels[c]) }
        }
        #expect(out == pcm)
        #expect(decoder.md5Verified == true)
        // The pointCount seek table lands exactly.
        var seeker = try FLACSeekableDecoder(source: InMemorySource(sink.bytes))
        try seeker.seek(toSample: 25_000)
        let block = try #require(try seeker.nextBlock())
        #expect(block.channels[0].first == pcm[0][25_000])
    }

    @Test func emptyAndTinyStreamsRoundTrip() throws {
        let fmt = FLACStreamFormat(sampleRate: 44100, channelCount: 2, bitDepth: 16)
        // Empty (no samples at all).
        var opts = FLACEncodeOptions(preset: .fastest)
        opts.seekTable = .none
        opts.paddingBytes = 0
        var empty = InMemorySink()
        var encoder = try FLACStreamEncoder(format: fmt, options: opts)
        try encoder.finish(to: &empty)
        var dec = try FLACStreamDecoder(source: InMemorySource(empty.bytes))
        #expect(dec.streamInfo.totalSamples == 0)
        #expect(try dec.nextBlock() == nil)
        // A single sample (short block only).
        var one = InMemorySink()
        let single = [[Int32]([7]), [Int32]([-7])]
        try FLACStreamEncoder.encode(PCMBlock(format: fmt, channels: single), options: opts, to: &one)
        var dec2 = try FLACStreamDecoder(source: InMemorySource(one.bytes))
        let block = try #require(try dec2.nextBlock())
        #expect(block.channels == single)
        #expect(try dec2.nextBlock() == nil)
        #expect(dec2.md5Verified == true)
    }

    @Test func validationErrorsAreTyped() throws {
        let fmt = FLACStreamFormat(sampleRate: 44100, channelCount: 1, bitDepth: 16)
        let pcm = [ramp(64)]
        let block = PCMBlock(format: fmt, channels: pcm)

        // Block size out of range.
        #expect(throws: FLACError.self) {
            var sink = InMemorySink()
            try FLACStreamEncoder.encode(block, options: .init(blockSize: 8), to: &sink)
        }
        // Subset block-size cap for ≤ 48 kHz.
        #expect(throws: FLACError.self) {
            var sink = InMemorySink()
            try FLACStreamEncoder.encode(block, options: .init(blockSize: 16384), to: &sink)
        }
        // A sample outside the declared bit depth.
        let tooBig = [[Int32]([40_000])]
        #expect(throws: FLACError.self) {
            var sink = InMemorySink()
            try FLACStreamEncoder.encode(PCMBlock(format: fmt, channels: tooBig), options: .init(preset: .fastest), to: &sink)
        }
        // Encode after finish.
        var encoder = try FLACStreamEncoder(format: fmt, options: .init(preset: .fastest))
        var sink = InMemorySink()
        try encoder.finish(to: &sink)
        #expect(throws: FLACError.self) {
            try encoder.encode(block, to: &sink)
        }
        // Mixing sink kinds.
        var mixed = try FLACStreamEncoder(format: fmt, options: .init(preset: .fastest))
        var plain = PlainSink()
        try mixed.encode(block, to: &plain)
        #expect(throws: FLACError.self) {
            var seekable = InMemorySink()
            try mixed.encode(block, to: &seekable)
        }
    }

    @Test func referenceToolAcceptsOurOutput() throws {
        // CR-4 (partial): `flac -t` verifies our files when the reference tool
        // is present; skipped otherwise.
        guard let binary = ProcessInfo.processInfo.environment["FLAC_BIN"] else { return }
        let fmt = FLACStreamFormat(sampleRate: 44100, channelCount: 2, bitDepth: 16)
        let pcm = TestSignals.generate(.sinMix, format: fmt, frames: 20_000)
        var opts = FLACEncodeOptions(preset: .maximum)
        opts.seekTable = .everyNSamples(4096)
        var sink = InMemorySink()
        try FLACStreamEncoder.encode(PCMBlock(format: fmt, channels: pcm), options: opts, to: &sink)

        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("swiftflac-enc-\(ProcessInfo.processInfo.processIdentifier)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("ours.flac")
        try Data(sink.bytes).write(to: url)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: binary)
        process.arguments = ["-t", url.path]
        try process.run()
        process.waitUntilExit()
        #expect(process.terminationStatus == 0, "reference `flac -t` rejected our output")
    }
}
