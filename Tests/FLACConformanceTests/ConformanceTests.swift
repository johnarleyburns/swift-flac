// SPDX-License-Identifier: LGPL-3.0-or-later
import Foundation
import Testing
@testable import FLACDecoder
@testable import FLACModel
@testable import FLACPrimitives

/// CR-2: the decoder must reproduce the exact values of the three worked
/// decoding examples in RFC 9639 Appendix D — STREAMINFO fields, decoded PCM,
/// and MD5 verification.
@Suite struct ConformanceTests {

    /// Test-environment helpers for gated suites (spec §40, §45).
    enum Env {
        /// The conformance-corpus directory: `FLAC_CORPUS` when set and
        /// present, else the committed fixtures under Tests/Fixtures/corpus.
        /// Nil disables the corpus suite.
        static var corpusDir: String? {
            if let dir = ProcessInfo.processInfo.environment["FLAC_CORPUS"],
               FileManager.default.fileExists(atPath: dir) {
                return dir
            }
            let root = URL(fileURLWithPath: #filePath)
                .deletingLastPathComponent() // Tests/FLACConformanceTests
                .deletingLastPathComponent() // Tests
                .deletingLastPathComponent() // package root
            let fixtures = root.appendingPathComponent("Tests/Fixtures/corpus").path
            return FileManager.default.fileExists(atPath: fixtures) ? fixtures : nil
        }
    }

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

    @Test func rfcAppendixD_example1() throws {
        let bytes = RFCVectors.hexBytes(RFCVectors.example1Hex)
        #expect(bytes.count == 57)

        var decoder = try FLACStreamDecoder(source: InMemorySource(bytes))
        // STREAMINFO per RFC §D.1.3.
        #expect(decoder.streamInfo.minBlockSize == 4096)
        #expect(decoder.streamInfo.maxBlockSize == 4096)
        #expect(decoder.streamInfo.minFrameSize == 15)
        #expect(decoder.streamInfo.maxFrameSize == 15)
        #expect(decoder.streamInfo.sampleRate == 44100)
        #expect(decoder.streamInfo.channelCount == 2)
        #expect(decoder.streamInfo.bitDepth == 16)
        #expect(decoder.streamInfo.totalSamples == 1)
        #expect(decoder.streamInfo.md5 == RFCVectors.example1MD5)
        #expect(decoder.firstFrameOffset == 42) // 0x2A

        let block = try #require(try decoder.nextBlock())
        #expect(block.channels == RFCVectors.example1ExpectedPCM)
        #expect(try decoder.nextBlock() == nil)
        #expect(decoder.isAtEnd)
        // MD5 of 0xf463b028 (interleaved LE 25588, 10416) must match §D.1.4.
        #expect(decoder.md5Verified == true)
    }

    @Test func rfcAppendixD_example2_md5Verifies() throws {
        let bytes = RFCVectors.hexBytes(RFCVectors.example2Hex)
        #expect(bytes.count == 227)

        var decoder = try FLACStreamDecoder(source: InMemorySource(bytes))
        // Metadata blocks per §D.2.3–§D.2.6.
        #expect(decoder.streamInfo.minBlockSize == 16)
        #expect(decoder.streamInfo.maxBlockSize == 16)
        #expect(decoder.streamInfo.minFrameSize == 23)
        #expect(decoder.streamInfo.maxFrameSize == 68)
        #expect(decoder.streamInfo.totalSamples == 19)
        #expect(decoder.metadata.count == 4)
        guard case .seekTable(let table) = decoder.metadata[1] else {
            Issue.record("expected seek table"); return
        }
        #expect(table.points.count == 1)
        #expect(table.points[0].sampleNumber == 0)
        guard case .vorbisComment(let vc) = decoder.metadata[2] else {
            Issue.record("expected vorbis comment"); return
        }
        #expect(vc.vendor == "reference libFLAC 1.3.3 20190804")
        #expect(vc.get("title") == "שלום")
        guard case .padding(let padding) = decoder.metadata[3] else {
            Issue.record("expected padding"); return
        }
        #expect(padding == 6)

        var pcm = [[Int32]](repeating: [], count: 2)
        while let block = try decoder.nextBlock() {
            for channel in 0..<2 { pcm[channel].append(contentsOf: block.channels[channel]) }
        }
        #expect(pcm == RFCVectors.example2ExpectedPCM)
        #expect(decoder.md5Verified == true) // §D.2.9
    }

    @Test func rfcAppendixD_example3_singleFrame() throws {
        let bytes = RFCVectors.hexBytes(RFCVectors.example3Hex)
        #expect(bytes.count == 73)

        var decoder = try FLACStreamDecoder(source: InMemorySource(bytes))
        #expect(decoder.streamInfo.sampleRate == 32000)
        #expect(decoder.streamInfo.channelCount == 1)
        #expect(decoder.streamInfo.bitDepth == 8)
        #expect(decoder.streamInfo.totalSamples == 24)

        var pcm = [[Int32]](repeating: [], count: 1)
        while let block = try decoder.nextBlock() {
            pcm[0].append(contentsOf: block.channels[0])
        }
        #expect(pcm == RFCVectors.example3ExpectedPCM)
        #expect(decoder.md5Verified == true)
    }

    @Test func rfcAppendixD_md5MismatchThrows() throws {
        // Corrupting the STREAMINFO MD5 (without touching the audio) must make
        // the end-of-stream verification throw .md5Mismatch.
        var bytes = RFCVectors.hexBytes(RFCVectors.example1Hex)
        bytes[0x1A] ^= 0xFF // first MD5 byte
        var decoder = try FLACStreamDecoder(source: InMemorySource(bytes))
        #expect(throws: FLACError.md5Mismatch) {
            while try decoder.nextBlock() != nil {}
        }
    }

    /// CR-1: every file in the conformance corpus must decode with the
    /// STREAMINFO MD5 verifying (the corpus's own MD5 is the oracle). Gated
    /// on `FLAC_CORPUS` or the committed fixtures under Tests/Fixtures/corpus
    /// (spec §45, Appendix J).
    @Test(.enabled(if: Env.corpusDir != nil))
    func decoderConformanceCorpus() throws {
        let dir = try #require(Env.corpusDir)
        let files = try FileManager.default.contentsOfDirectory(atPath: dir)
            .filter { $0.hasSuffix(".flac") }
            .sorted()
        #expect(!files.isEmpty, "corpus directory \(dir) contains no .flac files")
        for file in files {
            let url = URL(fileURLWithPath: dir).appendingPathComponent(file)
            let bytes = try [UInt8](Data(contentsOf: url))
            var decoder = try FLACStreamDecoder(source: InMemorySource(bytes))
            var produced = [[Int32]](repeating: [], count: decoder.streamInfo.channelCount)
            while let block = try decoder.nextBlock() {
                for c in 0..<produced.count { produced[c] += block.channels[c] }
            }
            // Corpus files carry a known MD5 in STREAMINFO; verification is
            // the oracle. (Files with an all-zero/unknown MD5 are skipped.)
            if decoder.streamInfo.md5.contains(where: { $0 != 0 }) {
                #expect(decoder.md5Verified == true, "MD5 mismatch decoding \(file)")
            }
            _ = produced
        }
    }
}
