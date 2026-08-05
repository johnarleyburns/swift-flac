// SPDX-License-Identifier: LGPL-3.0-or-later
import FLACModel
import FLACPrimitives

/// A streaming decoder for native FLAC streams (RFC 9639 §37): verifies the
/// `fLaC` signature, parses all metadata eagerly, then decodes frames one at a
/// time into planar `Int32` PCM.
///
/// Every decoded block is validated: frame-header CRC-8, frame-footer CRC-16,
/// coded-number consistency, and (on request) the STREAMINFO MD5 of the
/// interleaved PCM. Errors are always typed `FLACError` — the decoder never
/// traps on malformed input (spec NFR-8).
///
/// Not `Sendable`: it holds a byte source and running decode state; create one
/// per stream and use it from a single task.
public struct FLACStreamDecoder<Source: ByteSource> {
    /// The bit reader over the byte source. `internal` so the seek machinery
    /// (SeekEngine.swift, seekable sources only) can reposition it.
    internal var reader: BitReader<Source>
    /// The parsed STREAMINFO block.
    public let streamInfo: StreamInfo
    /// Every metadata block, in stream order, including STREAMINFO.
    public let metadata: [MetadataBlock]
    /// Whether MD5 verification was requested at construction.
    private let verifyMD5: Bool
    /// Whether an MD5 will actually be computed: verification on AND a
    /// non-zero STREAMINFO MD5.
    private let md5Enabled: Bool
    /// Whether MD5 verification is active. Starts as `md5Enabled`; a seek or
    /// resync disables it, because the digest is only meaningful for a
    /// whole-stream decode from sample 0. `internal` for the seek machinery.
    internal var md5Active: Bool
    private var md5 = MD5()

    /// `true` once the whole stream has been decoded (and, if requested, MD5
    /// verified).
    public internal(set) var isAtEnd = false

    /// Whether the decoded audio's MD5 matched STREAMINFO. `nil` while the
    /// stream is unfinished, when verification was disabled, when STREAMINFO
    /// carried an all-zero (unknown) MD5, or after the stream was seeked or
    /// resynced.
    public internal(set) var md5Verified: Bool?

    /// Byte offset of the first frame header. Seek-table offsets are relative
    /// to this position (RFC 9639 §8.5); recorded for the seekable decoder.
    public private(set) var firstFrameOffset: Int64 = 0

    /// The seek table, if the stream carries one. Used by the seekable
    /// decoder to jump straight to the frame at or before a target sample.
    internal let seekTable: SeekTable?

    /// The coded number of the last frame decoded without error (frame number
    /// for fixed blocking, first-sample number for variable), or -1 before any
    /// frame. Used by `resync()` for coded-number plausibility (spec
    /// Appendix I).
    internal var lastCodedNumber: Int64 = -1

    internal var frameIndex: UInt64 = 0
    internal var sampleIndex: Int64 = 0

    /// Creates a decoder over `source`, consuming it. Metadata is parsed
    /// eagerly; pass `verifyMD5: false` to skip the integrity hash (streaming
    /// callers that never read to the end pay no hash cost).
    public init(source: consuming Source, verifyMD5: Bool = true) throws {
        self.reader = BitReader(source)
        self.verifyMD5 = verifyMD5

        let signature = try reader.readBytes(4)
        guard signature == [0x66, 0x4C, 0x61, 0x43] else {
            throw FLACError.notFLAC
        }
        let blocks = try MetadataReader.readAll(from: &reader)
        guard case .streamInfo(let info)? = blocks.first else {
            throw FLACError.invalidStreamInfo("STREAMINFO must be the first metadata block")
        }
        guard !blocks.dropFirst().contains(where: { block in
            if case .streamInfo = block { return true }
            return false
        }) else {
            throw FLACError.invalidStreamInfo("duplicate STREAMINFO block")
        }
        self.streamInfo = info
        self.metadata = blocks
        self.md5Enabled = verifyMD5 && info.md5.contains(where: { $0 != 0 })
        self.md5Active = self.md5Enabled
        self.seekTable = Self.extractSeekTable(from: blocks)
        self.firstFrameOffset = reader.bitPosition / 8
    }

    private static func extractSeekTable(from blocks: [MetadataBlock]) -> SeekTable? {
        for block in blocks {
            if case .seekTable(let table) = block { return table }
        }
        return nil
    }

    /// Decodes the next frame, or returns `nil` at a clean end of stream.
    ///
    /// At the end of the stream, if MD5 verification is active, the running
    /// digest is compared to STREAMINFO and `.md5Mismatch` is thrown on
    /// disagreement (which also surfaces in `md5Verified == true` on match).
    public mutating func nextBlock() throws -> PCMBlock? {
        guard !isAtEnd else { return nil }

        // Collect every consumed byte so the frame can be CRC-checked. The
        // callback fires exactly once per byte as its final bit is consumed,
        // so the collection covers precisely the frame's byte-aligned span.
        var collected: [UInt8] = []
        reader.onByteConsumed = { byte in collected.append(byte) }
        defer { reader.onByteConsumed = nil }

        guard let header = try FrameReader.readHeader(streamInfo: streamInfo, from: &reader) else {
            isAtEnd = true
            if md5Active {
                let digest = md5.finalize()
                guard digest == streamInfo.md5 else {
                    throw FLACError.md5Mismatch
                }
                md5Verified = true
            }
            return nil
        }

        // Frame-header CRC-8 covers everything up to (not including) the
        // stored CRC byte, which is the last byte collected so far (RFC 9639
        // §9.1.8). Note: `collected` is NOT mutated here — it must stay whole
        // for the frame-footer CRC-16 below.
        guard !collected.isEmpty else {
            throw FLACError.invalidFrameHeader("no header bytes collected")
        }
        let storedHeaderCRC = collected.last!
        var headerCRC = CRC8()
        headerCRC.update(collected.dropLast())
        guard headerCRC.value == storedHeaderCRC else {
            throw FLACError.crcMismatch(kind: .header8)
        }

        // A fixed stream's coded number is the frame count; a variable
        // stream's is the first-sample number (RFC 9639 §9.1.5).
        switch header.blockingStrategy {
        case .fixed:
            guard header.codedNumber == frameIndex else {
                throw FLACError.invalidFrameHeader(
                    "frame number \(header.codedNumber) != expected \(frameIndex)"
                )
            }
        case .variable:
            guard header.codedNumber == UInt64(bitPattern: sampleIndex) else {
                throw FLACError.invalidFrameHeader(
                    "sample number \(header.codedNumber) != expected \(sampleIndex)"
                )
            }
        }

        // Decode one subframe per channel, applying wasted-bit left shifts
        // before decorrelation reversal (RFC 9639 §9.2.2).
        let blockSize = header.blockSize
        let channelCount = header.channelAssignment.channelCount
        var subblocks = [[Int64]]()
        subblocks.reserveCapacity(channelCount)
        for channel in 0..<channelCount {
            let isSide = channel == header.sideChannelIndex
            let depth = header.bitDepth + (isSide ? 1 : 0)
            let subframe = try SubframeReader.read(
                blockSize: blockSize,
                subframeBitDepth: depth,
                from: &reader
            )
            let wasted = subframe.wastedBits
            let shifted = subframe.samples(blockSize: blockSize).map { $0 << Int64(wasted) }
            subblocks.append(shifted)
        }

        // Byte-align, then verify the frame-footer CRC-16 over the whole
        // frame (header through the last subframe byte, including padding).
        reader.alignToByte()
        reader.onByteConsumed = nil
        let storedFooterCRC = try reader.readBitsWide(16)
        var footerCRC = CRC16()
        footerCRC.update(collected)
        guard footerCRC.value == UInt16(truncatingIfNeeded: storedFooterCRC) else {
            throw FLACError.crcMismatch(kind: .footer16)
        }

        // Reverse interchannel decorrelation and narrow to the frame's depth.
        let channels = try Decorrelation.reconstruct(
            assignment: header.channelAssignment,
            bitDepth: header.bitDepth,
            subblocks: subblocks
        )

        frameIndex += 1
        sampleIndex += Int64(blockSize)
        lastCodedNumber = Int64(bitPattern: header.codedNumber)

        if md5Active {
            md5AppendPlanar(channels, bitDepth: header.bitDepth, into: &md5)
        }

        let format = FLACStreamFormat(
            sampleRate: streamInfo.sampleRate,
            channelCount: channelCount,
            bitDepth: header.bitDepth
        )
        return PCMBlock(format: format, channels: channels)
    }
}
