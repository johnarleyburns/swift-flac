// SPDX-License-Identifier: LGPL-3.0-or-later
import FLACModel
import FLACPrimitives

/// A seekable decoder over a `SeekableByteSource` (RFC 9639 §8.5, spec
/// §23.4): wraps `FLACStreamDecoder` and adds constant-time seeking plus
/// player-side error recovery.
///
/// `seek(toSample:)` uses the stream's SEEKTABLE when present — a binary
/// search for the greatest point at or before the target, a byte seek to that
/// frame, and a forward decode discarding whole frames — and otherwise
/// bisects on the coded number by scanning for CRC-8-valid frame boundaries
/// (seekless seeking). Either way the next `nextBlock()` begins exactly at
/// the target sample.
///
/// `resync()` (spec Appendix I) lets a player that caught a `.crcMismatch`
/// skip to the next intact frame and keep decoding instead of aborting.
///
/// MD5 verification covers a whole-stream decode from sample 0 only: after a
/// seek or resync, `md5Verified` stays `nil`.
///
/// Not `Sendable`: it holds a byte source and running decode state; create one
/// per stream and use it from a single task.
public struct FLACSeekableDecoder<Source: SeekableByteSource> {
    private var core: FLACStreamDecoder<Source>
    /// Leading samples of the next decoded block to drop: the intra-block
    /// skip that lands `nextBlock()` exactly on the seek target.
    private var pendingSkip = 0

    /// Creates a decoder over `source`, consuming it. Metadata is parsed
    /// eagerly; pass `verifyMD5: false` to skip the integrity hash.
    public init(source: consuming Source, verifyMD5: Bool = true) throws {
        self.core = try FLACStreamDecoder(source: source, verifyMD5: verifyMD5)
    }

    /// The parsed STREAMINFO block.
    public var streamInfo: StreamInfo { core.streamInfo }
    /// Every metadata block, in stream order, including STREAMINFO.
    public var metadata: [MetadataBlock] { core.metadata }

    /// `true` once the whole stream has been decoded.
    public var isAtEnd: Bool { core.isAtEnd }

    /// Whether the decoded audio's MD5 matched STREAMINFO. `nil` while the
    /// stream is unfinished, when verification was disabled or the stream
    /// carried an unknown MD5, or once the stream was seeked or resynced.
    public var md5Verified: Bool? { core.md5Verified }

    /// Positions the decoder so the next `nextBlock()` returns audio
    /// containing sample `target` (spec §23.4): seek-table binary search when
    /// the stream carries a SEEKTABLE, else seekless bisection on the coded
    /// number. Throws `.seekOutOfRange` for a negative target or a target at
    /// or past the end (when the total sample count is known).
    public mutating func seek(toSample target: Int64) throws {
        pendingSkip = try core.seek(toSample: target)
    }

    /// Decodes the next frame, or returns `nil` at a clean end of stream.
    /// After a `seek(toSample:)`, the returned block begins exactly at the
    /// target sample (its leading samples are dropped internally).
    public mutating func nextBlock() throws -> PCMBlock? {
        guard var block = try core.nextBlock() else { return nil }
        if pendingSkip > 0 {
            let skip = Swift.min(pendingSkip, block.channels[0].count)
            for channel in block.channels.indices {
                block.channels[channel].removeFirst(skip)
            }
            pendingSkip = 0
        }
        return block
    }

    /// Skips to the next CRC-8-valid frame after a decode fault (spec
    /// Appendix I), returning `false` at end of stream. Player-side policy:
    /// a player that catches `.crcMismatch(.footer16)` on a damaged frame can
    /// `resync()` and continue — losing one frame of audio instead of the
    /// rest of the file. The strict `FLACStreamDecoder` remains terminal on
    /// CRC mismatch; recovery is opt-in through this decoder.
    public mutating func resync() throws -> Bool {
        guard try core.resyncInternal() else { return false }
        pendingSkip = 0
        return true
    }
}
