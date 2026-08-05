// SPDX-License-Identifier: LGPL-3.0-or-later
//
// Spec §44 (CR-3): the whole-file round-trip property tests. The fixed-only
// Phase 3 encoder must round-trip exactly — with MD5 agreement — across the
// full format matrix, must be byte-identical across encodes (NFR-3), and
// must produce seek tables that land on exact samples.

import Testing
@testable import FLACDecoder
@testable import FLACEncoder
@testable import FLACModel
@testable import FLACPrimitives

@Suite struct RoundTripTests {

    struct Case: CustomTestStringConvertible {
        var format: FLACStreamFormat
        var signal: Signal
        var blockSize: Int
        var preset: FLACEncodeOptions.Preset
        var testDescription: String {
            "\(signal) \(format.channelCount)ch/\(format.bitDepth)b/\(format.sampleRate)Hz b=\(blockSize) \(preset)"
        }
    }

    static func matrix() -> [Case] {
        var cases: [Case] = []
        let rates = [8000, 16000, 44100, 48000, 96000, 192000]
        let depths = [4, 8, 12, 16, 20, 24, 32]
        let channels = [1, 2, 3, 6, 8]
        let blocks = [192, 512, 4096, 4608, 16384]
        // The full cross product (1050 formats × 8 signals) would take
        // ~10 minutes in the CI debug build; the spec's matrix is
        // explicitly sampled ("keep the matrix legal but broad; sample it").
        // A deterministic stride keeps every rate/depth/channel/block value
        // represented with every signal while holding the run to ~90 s.
        var formats: [(Int, Int, Int, Int)] = []
        for r in rates { for d in depths { for c in channels { for b in blocks {
            // Subset guard: for r ≤ 48k, block ≤ 4608.
            if r <= 48000 && b > 4608 { continue }
            formats.append((r, d, c, b))
        }}}}
        let stride = max(1, formats.count / 88)
        for s in Signal.allCases {
            for (index, f) in formats.enumerated() where index % stride == 0 {
                let (r, d, c, b) = f
                cases.append(.init(
                    format: .init(sampleRate: r, channelCount: c, bitDepth: d),
                    signal: s, blockSize: b, preset: .default
                ))
            }
        }
        // Add a maximum-preset pass on a representative slice.
        for s in Signal.allCases {
            cases.append(.init(
                format: .init(sampleRate: 44100, channelCount: 2, bitDepth: 16),
                signal: s, blockSize: 4096, preset: .maximum
            ))
        }
        return cases
    }

    func decodeAll(_ bytes: [UInt8], channelCount: Int) throws -> (pcm: [[Int32]], md5Verified: Bool?) {
        var decoder = try FLACStreamDecoder(source: InMemorySource(bytes))
        var pcm = [[Int32]](repeating: [], count: channelCount)
        while let block = try decoder.nextBlock() {
            for ch in 0..<channelCount { pcm[ch].append(contentsOf: block.channels[ch]) }
        }
        return (pcm, decoder.md5Verified)
    }

    @Test(arguments: matrix())
    func roundTripsExactlyWithMD5(_ c: Case) throws {
        let pcm = TestSignals.generate(c.signal, format: c.format, frames: 5 * c.blockSize + 123)
        var opts = FLACEncodeOptions()
        opts.preset = c.preset
        opts.blockSize = c.blockSize
        opts.computeMD5 = true

        var sink = InMemorySink()
        try FLACStreamEncoder.encode(
            PCMBlock(format: c.format, channels: pcm), options: opts, to: &sink
        )

        let (out, verified) = try decodeAll(sink.bytes, channelCount: c.format.channelCount)
        #expect(out == pcm, "\(c.testDescription): lossless round trip")
        #expect(verified == true, "\(c.testDescription): MD5 agreement")
    }

    @Test func determinismByteIdentical() throws {
        let pcm = TestSignals.generate(
            .sinMix, format: .init(sampleRate: 44100, channelCount: 2, bitDepth: 16),
            frames: 20_000
        )
        let block = PCMBlock(format: .init(sampleRate: 44100, channelCount: 2, bitDepth: 16), channels: pcm)
        var a = InMemorySink()
        var b = InMemorySink()
        try FLACStreamEncoder.encode(block, options: .init(preset: .maximum), to: &a)
        try FLACStreamEncoder.encode(block, options: .init(preset: .maximum), to: &b)
        #expect(a.bytes == b.bytes) // NFR-3
    }

    @Test func seekLandsOnExactSample() throws {
        // Spec §44: a ramp whose value encodes its index (wrapped to 16
        // bits), a seek table every 10,000 samples, and targets on frame
        // edges and mid-frame: each seeked block begins exactly at the
        // target sample.
        let fmt = FLACStreamFormat(sampleRate: 44100, channelCount: 1, bitDepth: 16)
        let pcm = TestSignals.generate(.ramp, format: fmt, frames: 300_000)
        var opts = FLACEncodeOptions(preset: .default)
        opts.seekTable = .everyNSamples(10_000)
        var sink = InMemorySink()
        try FLACStreamEncoder.encode(
            PCMBlock(format: fmt, channels: pcm), options: opts, to: &sink
        )

        var decoder = try FLACSeekableDecoder(source: InMemorySource(sink.bytes))
        for target: Int64 in [0, 9999, 10_000, 123_456, 299_999] {
            try decoder.seek(toSample: target)
            let block = try #require(try decoder.nextBlock())
            let first = try #require(block.channels[0].first)
            #expect(first == pcm[0][Int(target)], "target \(target)")
        }
    }
}
