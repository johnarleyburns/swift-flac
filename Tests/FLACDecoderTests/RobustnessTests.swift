// SPDX-License-Identifier: LGPL-3.0-or-later
//
// NFR-8 / §48 robustness: arbitrary and mutated bytes must never crash,
// over-read, or over-allocate — only return a value or throw a typed
// `FLACError`. Stage 1 runs the arbitrary-bytes and mutation sweeps; the
// structure-aware fuzzers arrive with the seekable decoder.

import Testing
@testable import FLACDecoder
@testable import FLACModel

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

    private func ramp(_ start: Int32, _ count: Int, step: Int32 = 3) -> [Int32] {
        (0..<count).map { start + Int32($0) * step }
    }
}
