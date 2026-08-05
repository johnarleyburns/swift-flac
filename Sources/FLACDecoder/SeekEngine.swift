// SPDX-License-Identifier: LGPL-3.0-or-later
import FLACModel
import FLACPrimitives

// MARK: - Seeking & resync (seekable sources)
//
// Spec §23.4, §26, Appendix I. Everything here requires a `SeekableByteSource`
// and is exercised through `FLACSeekableDecoder`, which owns the public API;
// the methods below are the decode machinery itself.

extension FLACStreamDecoder where Source: SeekableByteSource {

    /// The byte offset of the next byte the reader will consume.
    internal var currentByteOffset: Int64 { reader.bitPosition / 8 }

    /// Positions the decoder at `byteOffset` — the start of a frame whose
    /// header is `header` — and reseeds decode state so the next
    /// `nextBlock()` validates against that frame. `firstSample` overrides
    /// the derived first-sample (used when a seek point supplies the exact
    /// value; for fixed-block streams the derivation assumes all prior frames
    /// were `maxBlockSize`).
    ///
    /// MD5 verification is disabled: the digest only covers a whole-stream
    /// decode from sample 0.
    internal mutating func restart(
        at byteOffset: Int64,
        header: FrameHeader,
        firstSample: Int64? = nil
    ) throws {
        try reader.reposition(toByteOffset: byteOffset)
        isAtEnd = false
        md5Active = false
        md5Verified = nil
        lastCodedNumber = Int64(bitPattern: header.codedNumber)
        switch header.blockingStrategy {
        case .fixed:
            frameIndex = header.codedNumber
            sampleIndex = firstSample
                ?? Int64(header.codedNumber) * Int64(streamInfo.maxBlockSize)
        case .variable:
            frameIndex = 0
            sampleIndex = firstSample ?? Int64(bitPattern: header.codedNumber)
        }
    }

    /// Parses and CRC-8-verifies the frame header starting at `byteOffset`,
    /// returning nil if the stream ends before a header completes or the
    /// CRC-8 does not match (i.e. the position is not a real frame boundary).
    /// The reader is left wherever the parse ended; callers reposition.
    internal mutating func probeFrameHeader(at byteOffset: Int64) throws -> FrameHeader? {
        try reader.reposition(toByteOffset: byteOffset)
        var collected: [UInt8] = []
        reader.onByteConsumed = { byte in collected.append(byte) }
        defer { reader.onByteConsumed = nil }
        guard let header = try FrameReader.readHeader(streamInfo: streamInfo, from: &reader),
              let stored = collected.last
        else {
            return nil
        }
        var crc = CRC8()
        crc.update(collected.dropLast())
        guard crc.value == stored else { return nil }
        return header
    }

    /// Scans forward from `start` for the next CRC-8-valid frame header — a
    /// byte `0xFF` followed by `0xF8`/`0xF9` (the sync code plus the blocking
    /// bit, RFC 9639 §13), then a full header parse with a passing CRC-8.
    /// Returns the candidate's byte offset and header, or nil at end of
    /// stream. Used by seekless bisection and `resync()`.
    internal mutating func scanForNextValidFrame(
        from start: Int64
    ) throws -> (byteOffset: Int64, header: FrameHeader)? {
        try reader.reposition(toByteOffset: start)
        var prev: UInt8 = 0
        var pos = start
        while true {
            let byte: UInt8
            do {
                byte = try reader.readByte()
            } catch {
                guard case FLACError.truncated(expected: 8, got: _) = error else { throw error }
                return nil
            }
            if prev == 0xFF, byte == 0xF8 || byte == 0xF9 {
                let candidate = pos - 1
                if let header = try? probeFrameHeader(at: candidate) {
                    return (candidate, header)
                }
                // Not a real boundary: resume one byte after the candidate pair.
                try reader.reposition(toByteOffset: pos)
            }
            prev = byte
            pos += 1
        }
    }

    /// The first sample carried by the frame described by `header`.
    /// For variable-blocking streams this is the coded number; for
    /// fixed-blocking streams it is derived from the frame number and
    /// `maxBlockSize` (exact when all frames are `maxBlockSize` — the last
    /// frame of a stream may be short, but then it is also the only frame a
    /// seek can land on past the derivation).
    internal func firstSample(of header: FrameHeader) -> Int64 {
        switch header.blockingStrategy {
        case .variable:
            return Int64(bitPattern: header.codedNumber)
        case .fixed:
            return Int64(header.codedNumber) * Int64(streamInfo.maxBlockSize)
        }
    }

    /// The greatest real seek point with `sampleNumber <= target`, or nil.
    /// Placeholders (RFC 9639 §8.5) never match.
    internal func bestSeekPoint(atOrBefore target: Int64) -> SeekPoint? {
        guard let table = seekTable else { return nil }
        let target = UInt64(target)
        var best: SeekPoint?
        for point in table.points where !point.isPlaceholder && point.sampleNumber <= target {
            if best == nil || point.sampleNumber > best!.sampleNumber {
                best = point
            }
        }
        return best
    }

    /// Seekless seeking (spec §23.4): bisects on the coded number over byte
    /// offsets, scanning for CRC-8-valid frame boundaries at each probe, and
    /// returns the byte offset of a frame whose first sample is `<= target`
    /// (`firstFrameOffset` when nothing better is found — the first frame
    /// always precedes the target since targets are non-negative).
    internal mutating func bisectFrameStart(forSample target: Int64) throws -> Int64 {
        var lo = firstFrameOffset
        var hi = reader.sourceLength
        while hi - lo > 1 {
            let mid = lo + (hi - lo) / 2
            guard let found = try scanForNextValidFrame(from: mid) else {
                // No frame in [mid, end): the target frame is before mid.
                if hi == mid { break }
                hi = mid
                continue
            }
            if firstSample(of: found.header) <= target {
                // The frame at `found.byteOffset` still precedes the target;
                // move the lower bound up. (Always progress: the scan starts
                // at mid > lo, so the found frame lies beyond lo.)
                lo = found.byteOffset
            } else {
                // The found frame is past the target; move the upper bound
                // down. If the scan found nothing between mid and hi, the
                // bounds are adjacent frames and lo is the answer.
                if found.byteOffset >= hi { break }
                hi = found.byteOffset
            }
        }
        return lo
    }

    /// Positions the decoder so the next `nextBlock()` returns audio
    /// containing sample `target`, and returns how many leading samples of
    /// that block the caller must drop (the intra-block skip). See
    /// `FLACSeekableDecoder.seek(toSample:)`.
    internal mutating func seek(toSample target: Int64) throws -> Int {
        guard target >= 0 else {
            throw FLACError.seekOutOfRange
        }
        if streamInfo.totalSamples > 0, target >= streamInfo.totalSamples {
            throw FLACError.seekOutOfRange
        }

        // Preferred path: the greatest seek-table point at or before the
        // target (RFC 9639 §8.5). The point supplies the exact first sample
        // of its frame and its byte offset, so this is a single probe.
        if let point = bestSeekPoint(atOrBefore: target) {
            let offset = firstFrameOffset + Int64(bitPattern: point.byteOffset)
            if let header = try? probeFrameHeader(at: offset) {
                try restart(at: offset, header: header, firstSample: Int64(bitPattern: point.sampleNumber))
                return try skipForward(toSample: target)
            }
            // A point whose frame does not probe (corrupt table) falls
            // through to seekless bisection.
        }

        // Fallback: seekless bisection on the coded number (spec §23.4).
        let offset = try bisectFrameStart(forSample: target)
        guard let header = try? probeFrameHeader(at: offset),
              firstSample(of: header) <= target
        else {
            // No frame boundary found anywhere (corrupt stream head).
            throw FLACError.seekOutOfRange
        }
        try restart(at: offset, header: header)
        return try skipForward(toSample: target)
    }

    /// From a decoder positioned at a frame whose first sample is `<= target`
    /// (the `restart` seeding), finds the frame containing `target`, leaving
    /// the decoder positioned at that frame's header without consuming it,
    /// and returns the intra-block skip: the number of leading samples of
    /// that frame to drop. The caller's next `nextBlock()` therefore returns
    /// the target frame, beginning at `target`.
    private mutating func skipForward(toSample target: Int64) throws -> Int {
        var firstSample = sampleIndex
        while true {
            let frameStart = currentByteOffset
            guard let header = try? probeFrameHeader(at: frameStart) else {
                // Clean end of stream before the target was reached: either
                // the file has no audio there, or (unknown totalSamples) the
                // target was past the end.
                throw FLACError.seekOutOfRange
            }
            let blockSize = header.blockSize
            if firstSample + Int64(blockSize) > target {
                // The target lies in this frame. Leave the reader at its
                // start so the caller's next nextBlock() decodes it.
                try reader.reposition(toByteOffset: frameStart)
                return Int(Swift.max(0, target - firstSample))
            }
            // Whole frame precedes the target: decode and discard it, which
            // also advances the coded-number counters for the next frame.
            try reader.reposition(toByteOffset: frameStart)
            guard try nextBlock() != nil else {
                throw FLACError.seekOutOfRange
            }
            firstSample += Int64(blockSize)
        }
    }

    /// Player-side error recovery (spec §26, Appendix I). From the current
    /// byte position, scans forward for the next CRC-8-valid frame header
    /// whose coded number is not behind the last successfully decoded frame;
    /// on success, positions the decoder at that frame and returns true, or
    /// false when the stream ends first. MD5 verification is disabled once a
    /// resync happens (audio was skipped).
    internal mutating func resyncInternal() throws -> Bool {
        var pos = (reader.bitPosition + 7) / 8 // round up to a byte boundary
        while let found = try scanForNextValidFrame(from: pos) {
            if Int64(bitPattern: found.header.codedNumber) >= lastCodedNumber {
                try restart(at: found.byteOffset, header: found.header)
                return true
            }
            pos = found.byteOffset + 2
        }
        return false
    }
}
