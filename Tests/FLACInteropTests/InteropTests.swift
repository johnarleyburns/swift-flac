// SPDX-License-Identifier: LGPL-3.0-or-later
//
// CR-5 (partial, Phase 1): files produced by the reference `flac` tool must
// decode on our decoder to PCM identical to the input, with MD5 verification
// succeeding. Gated on `FLAC_BIN` — skipped (not failed) when the reference
// tool is absent, so the core suite runs anywhere.

import Foundation
import Testing
@testable import FLACDecoder
@testable import FLACEncoder
@testable import FLACModel
@testable import FLACPrimitives

/// CR-4/CR-5 (Phase 3): files produced by the reference `flac` tool decode on
/// our decoder, and files produced by our encoder decode on the reference
/// tool — PCM identical to the input in both directions. Gated on `FLAC_BIN`
/// — tests return early (not fail) when the reference tool is absent, so the
/// core suite runs anywhere.
@Suite struct InteropTests {

    func flacBinary() -> String? {
        ProcessInfo.processInfo.environment["FLAC_BIN"]
    }

    // MARK: - Our encode → reference decode (CR-4)

    /// Our fixed-only encoder's output must decode on the reference tool to
    /// exactly the input PCM (spec §46).
    @Test(arguments: [FLACEncodeOptions.Preset.fastest, .fast, .default, .high, .maximum])
    func ourEncodeDecodesOnReference(_ preset: FLACEncodeOptions.Preset) throws {
        guard let binary = flacBinary() else { return }
        let fmt = FLACStreamFormat(sampleRate: 44100, channelCount: 2, bitDepth: 16)
        let pcm = generatePCM(channels: 2, frames: 100_000)
        var opts = FLACEncodeOptions(preset: preset)
        opts.seekTable = .everyNSamples(8192)
        var sink = InMemorySink()
        try FLACStreamEncoder.encode(
            PCMBlock(format: fmt, channels: pcm), options: opts, to: &sink
        )
        let decodedWAV = try runFlacDecode(sink.bytes, binary: binary)
        #expect(pcmFromWAV(decodedWAV) == pcm, "preset \(preset)")
    }

    // MARK: - Reference encode → our decode

    /// The reference-encoder settings matrix from spec §46, Phase 1 subset
    /// (fixed-block-size streams; the variable-block-size case is separate).
    static let flagMatrix: [String] = [
        "-0", "-5", "-8",
        "-8 -e", "-8 -p",
        "-8 -A tukey(0.5)", "-8 -A subdivide_tukey(2)",
    ]

    @Test(arguments: flagMatrix)
    func referenceEncodeDecodesOnOurs(_ flags: String) throws {
        guard let binary = flacBinary() else { return }
        let channels = generatePCM(channels: 2, frames: 100_000)
        let wav = wavFromPCM(channels)
        let flacBytes = try runFlacEncode(wav, flags: flags, binary: binary)

        var decoder = try FLACStreamDecoder(source: InMemorySource(flacBytes))
        #expect(decoder.streamInfo.sampleRate == 44100)
        #expect(decoder.streamInfo.channelCount == 2)
        #expect(decoder.streamInfo.bitDepth == 16)

        var out = [[Int32]](repeating: [], count: 2)
        while let block = try decoder.nextBlock() {
            for ch in 0..<2 { out[ch].append(contentsOf: block.channels[ch]) }
        }
        #expect(out == channels, "flags: \(flags)")
        #expect(decoder.md5Verified == true, "flags: \(flags)")
    }

    @Test func referenceVariableBlockSizeDecodes() throws {
        guard let binary = flacBinary() else { return }
        // `--variable-block-size` was removed in newer reference builds; skip
        // (not fail) when the installed tool lacks the flag.
        guard try supportsVariableBlockSize(binary) else {
            print("skipping variable-block-size interop: flac lacks the flag")
            return
        }
        let channels = generatePCM(channels: 2, frames: 60_000)
        let flacBytes = try runFlacEncode(
            wavFromPCM(channels),
            flags: "--lax --variable-block-size -8",
            binary: binary
        )
        var decoder = try FLACStreamDecoder(source: InMemorySource(flacBytes))
        var out = [[Int32]](repeating: [], count: 2)
        while let block = try decoder.nextBlock() {
            for ch in 0..<2 { out[ch].append(contentsOf: block.channels[ch]) }
        }
        #expect(out == channels)
        #expect(decoder.md5Verified == true)
    }

    func supportsVariableBlockSize(_ binary: String) throws -> Bool {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: binary)
        process.arguments = ["--help"]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        try process.run()
        process.waitUntilExit()
        let output = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        return output.contains("variable-block-size")
    }

    @Test func referenceOutputEqualsOurDecodeOfSamples() throws {
        guard let binary = flacBinary() else { return }
        // Decode a reference file with the reference decoder and with ours;
        // both must equal the input PCM.
        let channels = generatePCM(channels: 1, frames: 50_000)
        let flacBytes = try runFlacEncode(wavFromPCM(channels), flags: "-8", binary: binary)
        let refWAV = try runFlacDecode(flacBytes, binary: binary)

        var decoder = try FLACStreamDecoder(source: InMemorySource(flacBytes))
        var out = [[Int32]](repeating: [], count: 1)
        while let block = try decoder.nextBlock() {
            out[0].append(contentsOf: block.channels[0])
        }
        #expect(out == channels)
        #expect(pcmFromWAV(refWAV) == channels)
    }

    // MARK: - Helpers

    /// Deterministic splitmix64 for reproducible test signals.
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

    /// A mix of tones, full-scale impulses and DC plateaus — the archetypes
    /// that stress predictors, decorrelation, and extremes.
    func generatePCM(channels: Int, frames: Int, seed: UInt64 = 0x9E37_79B9) -> [[Int32]] {
        var rng = SeededRNG(seed: seed)
        let hi = Int32(Int16.max)
        return (0..<channels).map { ch in
            (0..<frames).map { i in
                switch i {
                case 0: return hi // full-scale impulse at the start
                case frames / 2: return Int32(Int16.min) // full-scale negative impulse
                case 1000...1000 + channels: return hi / 2 // DC plateau
                default:
                    let a = sin(Double(i) * 0.02 + Double(ch)) * 0.6
                    let b = sin(Double(i) * 0.11) * 0.3
                    // Low-amplitude deterministic noise in [-0.05, 0.05].
                    let noise = Double(Int32(truncatingIfNeeded: rng.next() >> 33)) / 2_147_483_648.0 * 0.1
                    return Int32((a + b + noise).rounded() * 32_767)
                }
            }
        }
    }

    /// Writes a canonical 16-bit PCM WAV (44-byte header + LE samples).
    func wavFromPCM(_ channels: [[Int32]]) -> [UInt8] {
        let sampleRate = 44100
        let bitDepth = 16
        let bytesPerSample = bitDepth / 8
        let channelCount = channels.count
        let frames = channels[0].count
        let dataSize = frames * channelCount * bytesPerSample

        var out = [UInt8]()
        out.append(contentsOf: Array("RIFF".utf8))
        out.append(contentsOf: le32(UInt32(36 + dataSize)))
        out.append(contentsOf: Array("WAVE".utf8))
        out.append(contentsOf: Array("fmt ".utf8))
        out.append(contentsOf: le32(16))
        out.append(contentsOf: le16(1)) // PCM
        out.append(contentsOf: le16(UInt16(channelCount)))
        out.append(contentsOf: le32(UInt32(sampleRate)))
        out.append(contentsOf: le32(UInt32(sampleRate * channelCount * bytesPerSample)))
        out.append(contentsOf: le16(UInt16(channelCount * bytesPerSample)))
        out.append(contentsOf: le16(UInt16(bitDepth)))
        out.append(contentsOf: Array("data".utf8))
        out.append(contentsOf: le32(UInt32(dataSize)))
        for i in 0..<frames {
            for ch in 0..<channelCount {
                let v = UInt16(bitPattern: Int16(truncatingIfNeeded: channels[ch][i]))
                out.append(UInt8(v & 0xFF))
                out.append(UInt8((v >> 8) & 0xFF))
            }
        }
        return out
    }

    /// Reads a 16-bit PCM WAV into planar channels.
    func pcmFromWAV(_ wav: [UInt8]) -> [[Int32]] {
        let channelCount = Int(UInt16(wav[22]) | (UInt16(wav[23]) << 8))
        let bytes = Array(wav[44...]) // skip the 44-byte header
        var out = [[Int32]](repeating: [], count: channelCount)
        var i = 0
        while i + 1 < bytes.count {
            for ch in 0..<channelCount {
                guard i + 1 < bytes.count else { break }
                let value = UInt16(bytes[i]) | (UInt16(bytes[i + 1]) << 8)
                out[ch].append(Int32(Int16(bitPattern: value)))
                i += 2
            }
        }
        return out
    }

    func le16(_ value: UInt16) -> [UInt8] {
        [UInt8(value & 0xFF), UInt8((value >> 8) & 0xFF)]
    }

    func le32(_ value: UInt32) -> [UInt8] {
        [UInt8(value & 0xFF), UInt8((value >> 8) & 0xFF), UInt8((value >> 16) & 0xFF), UInt8((value >> 24) & 0xFF)]
    }

    /// Runs `flac <flags> -f -o out.flac in.wav` and returns the .flac bytes.
    func runFlacEncode(_ wav: [UInt8], flags: String, binary: String) throws -> [UInt8] {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let inURL = dir.appendingPathComponent("in.wav")
        let outURL = dir.appendingPathComponent("out.flac")
        try Data(wav).write(to: inURL)
        try shell([binary] + flags.split(separator: " ").map(String.init)
            + ["-f", "-o", outURL.path, inURL.path])
        return try [UInt8](Data(contentsOf: outURL))
    }

    /// Runs `flac -d -f -o out.wav in.flac` and returns the decoded WAV bytes.
    func runFlacDecode(_ flacBytes: [UInt8], binary: String) throws -> [UInt8] {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let inURL = dir.appendingPathComponent("in.flac")
        let outURL = dir.appendingPathComponent("out.wav")
        try Data(flacBytes).write(to: inURL)
        try shell([binary, "-d", "-f", "-o", outURL.path, inURL.path])
        return try [UInt8](Data(contentsOf: outURL))
    }

    func makeTempDir() throws -> URL {
        // Unique per invocation: parameterized tests run concurrently and must
        // not clobber each other's scratch files.
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("swiftflac-interop-\(ProcessInfo.processInfo.processIdentifier)-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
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
        pipe.fileHandleForReading.readDataToEndOfFile()
        return ""
    }
}
