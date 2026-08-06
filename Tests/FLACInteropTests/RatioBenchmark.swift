// SPDX-License-Identifier: LGPL-3.0-or-later
//
// Spec §47 (CR-8): the compression-ratio benchmark. On each clip of the
// three-corpus benchmark set (CD music, spoken word/audiobook, hi-res) the
// `.maximum` preset must stay within the hard ceiling of 2% per clip and the
// aggregate target of 0.5% of a pinned `flac -8` encode — the ratio-parity
// gate of Phase 4. Gated on `FLAC_BIN` like the interop suite.
//
// The corpus is generated deterministically in code (same signal archetypes
// as the round-trip matrix), so the gate runs anywhere the reference tool is
// installed, with no checked-in audio.

import Foundation
import Testing
@testable import FLACEncoder
@testable import FLACModel
@testable import FLACPrimitives

/// The three benchmark corpora of spec §IX.2: CD music, spoken-word
/// (audiobook), and hi-res. Each clip is a deterministic archetype of its
/// class, seeded so failures replay.
enum BenchCorpus: CaseIterable {
    case music
    case speech
    case hiRes

    var name: String {
        switch self {
        case .music: "music-cd"
        case .speech: "speech-audiobook"
        case .hiRes: "hiRes-24bit"
        }
    }

    var format: FLACStreamFormat {
        switch self {
        case .music, .speech:
            FLACStreamFormat(sampleRate: 44_100, channelCount: 1, bitDepth: 16)
        case .hiRes:
            FLACStreamFormat(sampleRate: 96_000, channelCount: 2, bitDepth: 24)
        }
    }

    /// Seconds of audio (kept short so the gate runs in CI time; the ratio
    /// deltas are stable well before 10 s for these archetypes).
    var duration: Double {
        switch self {
        case .music: 8
        case .speech: 8
        case .hiRes: 6
        }
    }

    /// Deterministic splitmix64 so the corpus replays across runs.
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

    var pcm: [[Int32]] {
        let rate = Double(format.sampleRate)
        let frames = Int(duration * rate)
        let channels = format.channelCount
        let bits = format.bitDepth
        let maxValue = Double(1 << (bits - 1))
        var rng = SeededRNG(seed: 0x5EED_0000 | UInt64(Self.allCases.firstIndex(of: self) ?? 0))
        let noise: () -> Double = {
            Double(Int32(truncatingIfNeeded: rng.next() >> 33)) / 2_147_483_648.0
        }
        return (0..<channels).map { channel in
            (0..<frames).map { i in
                let t = Double(i) / rate
                let value: Double
                switch self {
                case .music:
                    // Polyphonic music: three moving chords, each with
                    // harmonic partials, a soft noise floor, and percussive
                    // transients every half second.
                    let chord = [(220.0, 0.30), (277.18, 0.22), (329.63, 0.25), (415.3, 0.18)]
                        + [(293.66, 0.26), (349.23, 0.20), (440.0, 0.22), (523.25, 0.14)]
                    let noteIndex = Int(t * 2.0) % chord.count
                    var v = 0.0
                    for (k, (freq, amp)) in chord.enumerated() {
                        let active = (k == noteIndex || k == (noteIndex + 1) % chord.count) ? 1.0 : 0.15
                        for h in 1...4 {
                            v += amp * active * sin(2 * .pi * freq * Double(h) * t + Double(h) * 0.7)
                                / Double(h) * (h == 1 ? 1.0 : 0.4)
                        }
                    }
                    // Percussive transient at each 0.5 s boundary.
                    let phase = t.truncatingRemainder(dividingBy: 0.5)
                    if phase < 0.01 {
                        v += 0.5 * exp(-phase / 0.004) * sin(2 * .pi * 1800 * t)
                    }
                    value = v + 0.004 * noise()

                case .speech:
                    // Spoken word: a formant-like voiced tone, syllable-rate
                    // amplitude modulation, pauses, and light aspiration.
                    let syllable = 0.16
                    let phase = t.truncatingRemainder(dividingBy: syllable * 2)
                    let envelope = phase < 0.5 * syllable ? sin(.pi * phase / syllable)
                        : phase < 1.35 * syllable ? 0.85 : 0.0
                    let vibrato = 0.02 * sin(2 * .pi * 5 * t)
                    let pitch = 130 * (1 + vibrato)
                    var v = 0.55 * envelope * sin(2 * .pi * pitch * t)
                    v += 0.25 * envelope * sin(2 * .pi * 2 * pitch * t)
                    v += 0.10 * envelope * sin(2 * .pi * 3.5 * pitch * t)
                    // Fricative bursts between syllables.
                    if phase > 1.35 * syllable && phase < 1.7 * syllable {
                        v += 0.05 * noise() * 20
                    }
                    value = v

                case .hiRes:
                    // Hi-res: dense harmonic stack out to 20 kHz plus a
                    // 24-bit-depth noise floor — stresses high orders and
                    // the wide residual range.
                    var v = 0.0
                    for (k, freq) in [180.0, 500.0, 1300.0, 4200.0, 9000.0, 16_000.0]
                        .enumerated() {
                        let amp = 0.25 / Double(k + 1)
                        for h in 1...3 {
                            v += amp * sin(2 * .pi * freq * Double(h) * t + Double(h) * 0.3)
                        }
                    }
                    v += 0.15 * sin(2 * .pi * 60 * t)
                    v += 0.002 * noise()
                    value = v
                }
                return Int32(max(-maxValue, min(maxValue - 1, value * (maxValue - 1))))
            }
        }
    }
}

/// Spec §47: `.maximum` vs a pinned `flac -8`, per clip and aggregate.
@Suite(.enabled(if: ProcessInfo.processInfo.environment["FLAC_BIN"] != nil))
struct RatioBenchmark {

    struct Result {
        let name: String
        let ours: Int
        let reference: Int
        var deltaPct: Double {
            (Double(ours) - Double(reference)) / Double(reference) * 100
        }
    }

    @Test func maximumPresetMatchesReferenceMinus8() throws {
        let binary = try #require(ProcessInfo.processInfo.environment["FLAC_BIN"])
        var results: [Result] = []

        for clip in BenchCorpus.allCases {
            let pcm = clip.pcm
            let ours = try encodeToBytes(clip, pcm: pcm).count
            let reference = try runFlacEncode(wavFromPCM(clip.format, pcm: pcm), flags: "-8", binary: binary).count
            results.append(Result(name: clip.name, ours: ours, reference: reference))
        }

        for r in results {
            // G3/CR-8 hard ceiling: no clip more than 2% larger than `flac -8`.
            #expect(
                r.deltaPct <= 2.0,
                "\(r.name): ours \(r.ours) vs ref \(r.reference) (\(String(format: "%.3f", r.deltaPct))%)"
            )
        }
        let average = results.map(\.deltaPct).reduce(0, +) / Double(results.count)
        print("Average size delta vs flac -8: \(String(format: "%.3f", average))%")
        for r in results {
            print("  \(r.name): \(String(format: "%.3f", r.deltaPct))% (ours \(r.ours), ref \(r.reference))")
        }
        // G3/CR-8 aggregate target: at most 0.5% larger on average.
        #expect(
            average <= 0.5,
            "aggregate \(String(format: "%.3f", average))% exceeds the 0.5% target"
        )
    }

    // MARK: - Helpers

    func encodeToBytes(_ clip: BenchCorpus, pcm: [[Int32]]) throws -> [UInt8] {
        var options = FLACEncodeOptions(preset: .maximum)
        options.computeMD5 = true
        var sink = InMemorySink()
        try FLACStreamEncoder.encode(
            PCMBlock(format: clip.format, channels: pcm), options: options, to: &sink
        )
        return sink.bytes
    }

    /// Writes a PCM WAV (16- or 24-bit little-endian, 44-byte header) for the
    /// reference encoder.
    func wavFromPCM(_ format: FLACStreamFormat, pcm: [[Int32]]) -> [UInt8] {
        let bytesPerSample = format.bitDepth / 8
        let channelCount = format.channelCount
        let frames = pcm[0].count
        let dataSize = frames * channelCount * bytesPerSample

        var out = [UInt8]()
        out.append(contentsOf: Array("RIFF".utf8))
        out.append(contentsOf: le32(UInt32(36 + dataSize)))
        out.append(contentsOf: Array("WAVE".utf8))
        out.append(contentsOf: Array("fmt ".utf8))
        out.append(contentsOf: le32(16))
        out.append(contentsOf: le16(1)) // PCM
        out.append(contentsOf: le16(UInt16(channelCount)))
        out.append(contentsOf: le32(UInt32(format.sampleRate)))
        out.append(contentsOf: le32(UInt32(format.sampleRate * channelCount * bytesPerSample)))
        out.append(contentsOf: le16(UInt16(channelCount * bytesPerSample)))
        out.append(contentsOf: le16(UInt16(format.bitDepth)))
        out.append(contentsOf: Array("data".utf8))
        out.append(contentsOf: le32(UInt32(dataSize)))
        for i in 0..<frames {
            for ch in 0..<channelCount {
                let v = Int64(pcm[ch][i])
                let clamped = max(-(1 << Int64(format.bitDepth - 1)), min((1 << Int64(format.bitDepth - 1)) - 1, v))
                if bytesPerSample == 2 {
                    let u = UInt16(bitPattern: Int16(truncatingIfNeeded: clamped))
                    out.append(UInt8(u & 0xFF))
                    out.append(UInt8((u >> 8) & 0xFF))
                } else {
                    let u = UInt32(bitPattern: Int32(truncatingIfNeeded: clamped))
                    out.append(UInt8(u & 0xFF))
                    out.append(UInt8((u >> 8) & 0xFF))
                    out.append(UInt8((u >> 16) & 0xFF))
                }
            }
        }
        return out
    }

    func le16(_ value: UInt16) -> [UInt8] {
        [UInt8(value & 0xFF), UInt8((value >> 8) & 0xFF)]
    }

    func le32(_ value: UInt32) -> [UInt8] {
        [UInt8(value & 0xFF), UInt8((value >> 8) & 0xFF),
         UInt8((value >> 16) & 0xFF), UInt8((value >> 24) & 0xFF)]
    }

    /// Runs `flac <flags> -f -o out.flac in.wav` and returns the .flac bytes.
    func runFlacEncode(_ wav: [UInt8], flags: String, binary: String) throws -> [UInt8] {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("swiftflac-bench-\(ProcessInfo.processInfo.processIdentifier)-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let inURL = dir.appendingPathComponent("in.wav")
        let outURL = dir.appendingPathComponent("out.flac")
        try Data(wav).write(to: inURL)
        try shell([binary] + flags.split(separator: " ").map(String.init)
            + ["-f", "-o", outURL.path, inURL.path])
        return try [UInt8](Data(contentsOf: outURL))
    }

    @discardableResult
    func shell(_ args: [String]) throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = args
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            throw FLACError.ioFailure(
                underlying: String(decoding: data, as: UTF8.self)
                    + " (exit \(process.terminationStatus))"
            )
        }
        return ""
    }
}
