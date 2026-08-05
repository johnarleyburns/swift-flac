// SPDX-License-Identifier: LGPL-3.0-or-later
//
// NFR-8 / §48 robustness: arbitrary and mutated bytes must never crash,
// over-read, or over-allocate — only return a value or throw a typed
// `FLACError`. The structure-aware fuzzers (declared huge lengths, seekable
// seeks, resync) arrive with the seekable decoder (spec §48, Phase 2).

import Testing
@testable import FLACDecoder
@testable import FLACModel
@testable import FLACPrimitives

@Suite struct RobustnessTests {

    /// A deterministic splitmix64 generator so failures replay.
    struct SeededRNG: RandomNumberGenerator {
        var state: UInt64
        init(seed: UInt64) { state = seed &* 0x2545_F491_4F6C_CD1D | 1 }
        mutating func next() -> UInt64 {
            state = state &+ 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return z ^ (z >> 31)
        }
    }

    /// Attempts a full decode; asserts it either succeeds or throws a
    /// `FLACError` — never traps, hangs, or over-reads.
    func decodeSafely(_ bytes: [UInt8]) {
        do {
            var decoder = try FLACStreamDecoder(source: InMemorySource(bytes))
            while try decoder.nextBlock() != nil {}
        } catch is FLACError {
            // Expected: typed rejection of malformed input.
        } catch {
            Issue.record("non-FLACError thrown: \(error)")
        }
    }

    /// Attempts a decode with random seeks on the seekable decoder; asserts
    /// only `FLACError`s escape, with `resync()` recovery attempted after
    /// faults.
    func seekDecodeSafely(_ bytes: [UInt8], rng: inout SeededRNG, iterations: Int = 8) {
        do {
            var decoder = try FLACSeekableDecoder(source: InMemorySource(bytes))
            for _ in 0..<iterations {
                let target = Int64.random(in: 0...Int64(bytes.count * 8), using: &rng)
                try decoder.seek(toSample: target)
                while try decoder.nextBlock() != nil {}
            }
        } catch is FLACError {
        } catch {
            Issue.record("non-FLACError thrown: \(error)")
        }
        // Recovery pass: after any fault, resync must terminate safely.
        do {
            var decoder = try FLACSeekableDecoder(source: InMemorySource(bytes))
            while true {
                do {
                    while try decoder.nextBlock() != nil {}
                    break
                } catch is FLACError {
                    guard try decoder.resync() else { break }
                }
            }
        } catch is FLACError {
            // Init or recovery faults on junk input are expected.
        } catch {
            Issue.record("non-FLACError thrown in recovery pass: \(error)")
        }
    }

    @Test func arbitraryBytesNeverTrap() {
        var rng = SeededRNG(seed: 7)
        for _ in 0..<10_000 {
            let n = Int.random(in: 0...4096, using: &rng)
            var junk = [UInt8](repeating: 0, count: n)
            for i in 0..<n { junk[i] = UInt8.random(in: 0...255, using: &rng) }
            decodeSafely(junk)
        }
    }

    @Test func mutatedValidFilesDoNotCrash() {
        // A locally-built multi-frame stream (fixed predictors, escapes,
        // constant and verbatim subframes) as the mutation base.
        let base = TestStream.makeStream(
            minBlockSize: 192, maxBlockSize: 192,
            sampleRate: 44100, channelCount: 2, bitDepth: 16,
            totalSamples: 384, md5: [UInt8](repeating: 0, count: 16),
            frames: [
                .init(frameNumber: 0, blockSize: 192, channelCode: 0b0001,
                      subframes: [(ramp(0, 192), 16), (ramp(-500, 192), 16)],
                      modes: [.fixed2, .fixed2], bitDepth: 16),
                .init(frameNumber: 1, blockSize: 192, channelCode: 0b1010,
                      subframes: [([Int32](repeating: 7, count: 192), 16),
                                  ([Int32](repeating: 0, count: 192), 17)],
                      modes: [.auto, .auto], bitDepth: 16),
            ]
        )
        var rng = SeededRNG(seed: 11)
        for _ in 0..<5_000 {
            var bytes = base
            let flips = Int.random(in: 1...8, using: &rng)
            for _ in 0..<flips {
                bytes[Int.random(in: 0..<bytes.count, using: &rng)] ^= UInt8.random(in: 1...255, using: &rng)
            }
            decodeSafely(bytes)
        }
    }

    @Test func truncationsOfValidFilesTerminateSafely() {
        let base = TestStream.makeStream(
            minBlockSize: 192, maxBlockSize: 192,
            sampleRate: 44100, channelCount: 1, bitDepth: 16,
            totalSamples: 384, md5: [UInt8](repeating: 0, count: 16),
            frames: [
                .init(frameNumber: 0, blockSize: 192, channelCode: 0b0000,
                      subframes: [(ramp(0, 192), 16)], modes: [.fixed2], bitDepth: 16),
                .init(frameNumber: 1, blockSize: 192, channelCode: 0b0000,
                      subframes: [(ramp(-300, 192), 16)], modes: [.fixed2], bitDepth: 16),
            ]
        )
        for length in 0..<base.count {
            decodeSafely(Array(base.prefix(length)))
        }
    }

    // MARK: - Structure-aware robustness (spec §48, Phase 2)

    @Test func declaredHugeLengthsAreRefusedNotAllocated() {
        // A metadata header claiming a 16 MiB VORBIS_COMMENT body with no
        // bytes behind it must throw truncation, not attempt a 16 MiB
        // allocation against a 4-byte input.
        var w = BitWriter()
        w.writeBit(0) // not last
        w.writeBits(7, 7) // VORBIS_COMMENT
        w.writeBits(0xFF_FFFF, 24) // length 16 MiB − 1
        #expect(throws: FLACError.self) {
            var r = BitReader(InMemorySource(w.bytes))
            _ = try MetadataReader.readAll(from: &r)
        }
    }

    @Test func seekableDecoderArbitraryBytesNeverTrap() {
        var rng = SeededRNG(seed: 23)
        for _ in 0..<3_000 {
            let n = Int.random(in: 0...4096, using: &rng)
            var junk = [UInt8](repeating: 0, count: n)
            for i in 0..<n { junk[i] = UInt8.random(in: 0...255, using: &rng) }
            seekDecodeSafely(junk, rng: &rng, iterations: 3)
        }
    }

    @Test func seekOnMutatedValidFilesNeverTrap() {
        // A valid multi-frame stream (variable blocking, side channels, a
        // seek table) mutated byte-wise: seeks, decodes, and resyncs must
        // all terminate safely.
        let base = TestStream.makeStream(
            minBlockSize: 192, maxBlockSize: 4096,
            sampleRate: 44100, channelCount: 2, bitDepth: 16,
            totalSamples: 1000, md5: [UInt8](repeating: 0, count: 16),
            frames: [
                .init(frameNumber: 0, blockSize: 192, channelCode: 0b0001,
                      subframes: [(ramp(0, 192), 16), (ramp(-500, 192), 16)],
                      modes: [.fixed2, .fixed2], bitDepth: 16),
                .init(frameNumber: 1, blockSize: 512, channelCode: 0b1010,
                      subframes: [([Int32](repeating: 7, count: 512), 16),
                                  ([Int32](repeating: 0, count: 512), 17)],
                      modes: [.auto, .auto], bitDepth: 16),
                .init(frameNumber: 2, blockSize: 296, channelCode: 0b0001,
                      subframes: [(ramp(2000, 296), 16), (ramp(-2000, 296), 16)],
                      modes: [.fixed2, .fixed2], bitDepth: 16),
            ],
            seekTable: SeekTable(points: [
                SeekPoint(sampleNumber: 0, byteOffset: 0, frameSamples: 192),
                SeekPoint(sampleNumber: 192, byteOffset: 200, frameSamples: 512),
                SeekPoint(sampleNumber: 704, byteOffset: 500, frameSamples: 296),
            ])
        )
        var rng = SeededRNG(seed: 29)
        for _ in 0..<2_000 {
            var bytes = base
            let flips = Int.random(in: 1...4, using: &rng)
            for _ in 0..<flips {
                bytes[Int.random(in: 0..<bytes.count, using: &rng)] ^= UInt8.random(in: 1...255, using: &rng)
            }
            seekDecodeSafely(bytes, rng: &rng)
        }
    }

    private func ramp(_ start: Int32, _ count: Int, step: Int32 = 3) -> [Int32] {
        (0..<count).map { start + Int32($0) * step }
    }
}
