// SPDX-License-Identifier: LGPL-3.0-or-later

/// MSB-first bit reader over a `ByteSource`.
///
/// Bit packing follows RFC 9639 §5: bits are consumed most-significant-first.
/// The reader keeps a byte buffer and a 64-bit accumulator; `readBits` is
/// capped at 57 bits per call so a single refill always suffices, and wider
/// fields (e.g. `u(64)` seek offsets) are composed via `readBitsWide`.
///
/// A frame's bytes are tracked for the footer CRC-16 through the
/// `onByteConsumed` callback, which fires exactly once per byte as its final
/// bit is consumed (a partially consumed byte is completed by
/// `alignToByte()`). The callback therefore covers precisely the frame's
/// byte-aligned span, never bytes buffered ahead.
public struct BitReader<Source: ByteSource> {
    private var source: Source
    private var buffer: [UInt8]
    private var bufferCount = 0
    private var bufferIndex = 0
    private var acc: UInt64 = 0
    private var accBits = 0
    private var partialByte: UInt8 = 0
    private var partialBits = 0

    /// Total bits consumed so far.
    public private(set) var bitPosition: Int64 = 0

    /// Called once per byte as its final bit is consumed.
    public var onByteConsumed: ((UInt8) -> Void)?

    /// Creates a reader over `source`, with an internal refill buffer of
    /// `bufferCapacity` bytes.
    public init(_ source: consuming Source, bufferCapacity: Int = 1 << 16) {
        self.source = source
        self.buffer = [UInt8](repeating: 0, count: bufferCapacity)
    }

    @inline(__always)
    private mutating func refill() throws {
        while accBits <= 56 {
            if bufferIndex == bufferCount {
                let count = try buffer.withUnsafeMutableBytes { raw in
                    try source.read(into: raw)
                }
                bufferIndex = 0
                bufferCount = count
                if count == 0 { return }
            }
            let byte = buffer[bufferIndex]
            bufferIndex += 1
            acc = (acc << 8) | UInt64(byte)
            accBits += 8
        }
    }

    /// Feeds already-consumed bits (in consumption order, MSB-first within the
    /// low bits of `value`) into the byte tracker, firing `onByteConsumed` for
    /// every completed byte.
    @inline(__always)
    private mutating func trackConsumed(_ value: UInt64, _ n: Int) {
        var remaining = n
        var bits = value
        while remaining > 0 {
            let take = Swift.min(8 - partialBits, remaining)
            let segment = (bits >> UInt64(remaining - take)) & ((UInt64(1) << UInt64(take)) - 1)
            partialByte = (partialByte << UInt64(take)) | UInt8(segment)
            partialBits += take
            bits &= (UInt64(1) << UInt64(remaining - take)) - 1
            remaining -= take
            if partialBits == 8 {
                onByteConsumed?(partialByte)
                partialByte = 0
                partialBits = 0
            }
        }
    }

    /// Reads `n` bits (0...57) as an unsigned value, MSB-first.
    public mutating func readBits(_ n: Int) throws -> UInt64 {
        precondition(n >= 0 && n <= 57, "readBits width must be in 0...57")
        if n == 0 { return 0 }
        if accBits < n { try refill() }
        guard accBits >= n else {
            throw FLACError.truncated(expected: n, got: accBits)
        }
        let shift = accBits - n
        let value = (acc >> UInt64(shift)) & ((UInt64(1) << UInt64(n)) - 1)
        accBits = shift
        acc &= (UInt64(1) << UInt64(shift)) - 1
        bitPosition += Int64(n)
        trackConsumed(value, n)
        return value
    }

    /// Reads one bit.
    @inline(__always)
    public mutating func readBit() throws -> UInt64 { try readBits(1) }

    /// Reads a wide unsigned value (up to 64 bits) by composing ≤57-bit reads.
    public mutating func readBitsWide(_ n: Int) throws -> UInt64 {
        precondition(n >= 0 && n <= 64, "readBitsWide width must be in 0...64")
        if n <= 57 { return try readBits(n) }
        let hi = try readBits(n - 32)
        let lo = try readBits(32)
        return (hi << 32) | lo
    }

    /// Reads a unary-coded value: zero bits counted until the terminating 1
    /// bit. The value 5 encodes as `0b000001`.
    public mutating func readUnary() throws -> UInt64 {
        var count: UInt64 = 0
        while true {
            if try readBits(1) == 1 { return count }
            count += 1
        }
    }

    /// Reads a signed two's-complement value of width `n` (1...33 typical;
    /// up to 57 supported), sign-extended to `Int64`.
    public mutating func readSigned(_ n: Int) throws -> Int64 {
        precondition(n >= 1 && n <= 57, "readSigned width must be in 1...57")
        let raw = try readBits(n)
        let signBit = UInt64(1) << UInt64(n - 1)
        return (raw & signBit) != 0
            ? Int64(bitPattern: raw | ~((signBit << 1) - 1))
            : Int64(raw)
    }

    /// Reads exactly 8 bits as a byte.
    public mutating func readByte() throws -> UInt8 {
        UInt8(truncatingIfNeeded: try readBits(8))
    }

    /// Reads `count` bytes. Throws `truncated` if the stream ends first.
    ///
    /// The returned array is never pre-allocated to the full declared size:
    /// capacity grows only as bytes actually arrive, so a stream that
    /// *declares* a huge length but carries few bytes throws `truncated`
    /// without a proportionally huge allocation (spec §48, Q.12).
    public mutating func readBytes(_ count: Int) throws -> [UInt8] {
        precondition(count >= 0, "readBytes count must be non-negative")
        var out = [UInt8]()
        out.reserveCapacity(Swift.min(count, 1 << 16))
        for _ in 0..<count {
            out.append(UInt8(truncatingIfNeeded: try readBits(8)))
        }
        return out
    }

    /// Skips `count` bits without materializing them. Fires `onByteConsumed`
    /// for any completed bytes (like `readBits`), so byte accounting stays
    /// exact. Throws `truncated` if the stream ends first.
    public mutating func skipBits(_ count: Int) throws {
        precondition(count >= 0, "skipBits count must be non-negative")
        var remaining = count
        while remaining > 0 {
            if accBits == 0 {
                let before = accBits
                try refill()
                if accBits == before {
                    throw FLACError.truncated(expected: remaining, got: 0)
                }
            }
            // Cap the chunk at 57: the accumulator can hold up to 64 bits
            // after a refill, and masking/shifting 64 bits would trap.
            let take = Swift.min(accBits, remaining, 57)
            let value = (acc >> UInt64(accBits - take)) & ((UInt64(1) << UInt64(take)) - 1)
            accBits -= take
            acc &= (UInt64(1) << UInt64(accBits)) - 1
            bitPosition += Int64(take)
            trackConsumed(value, take)
            remaining -= take
        }
    }

    /// Skips `count` whole bytes without materializing them. The reader MUST
    /// be byte-aligned (all metadata/frame structures the codec skips are
    /// byte-aligned); skipping does not fire `onByteConsumed`. Throws
    /// `truncated` if the stream ends first.
    public mutating func skipBytes(_ count: Int) throws {
        precondition(count >= 0, "skipBytes count must be non-negative")
        var remaining = count
        // Drain whole bytes already sitting in the accumulator.
        while accBits >= 8 && remaining > 0 {
            accBits -= 8
            acc &= (UInt64(1) << UInt64(accBits)) - 1
            bitPosition += 8
            remaining -= 1
        }
        // Any leftover partial byte would break alignment; callers guarantee
        // a byte-aligned position (asserted here as a programmer error). The
        // accumulator may legitimately hold whole buffered bytes (the reader
        // refills in bulk), so only the low bits matter.
        precondition(accBits % 8 == 0, "skipBytes requires byte alignment")
        while remaining > 0 {
            if bufferIndex == bufferCount {
                let read = try buffer.withUnsafeMutableBytes { raw in
                    try source.read(into: raw)
                }
                bufferIndex = 0
                bufferCount = read
                if read == 0 {
                    throw FLACError.truncated(expected: 8, got: 0)
                }
            }
            let take = Swift.min(remaining, bufferCount - bufferIndex)
            bufferIndex += take
            remaining -= take
            bitPosition += Int64(take) * 8
        }
    }

    /// Drops bits to the next byte boundary without reading further bytes,
    /// completing (and reporting) the trailing partial byte.
    public mutating func alignToByte() {
        let drop = accBits % 8
        if drop != 0 {
            let tail = (acc >> UInt64(accBits - drop)) & ((UInt64(1) << UInt64(drop)) - 1)
            accBits -= drop
            acc &= (UInt64(1) << UInt64(accBits)) - 1
            bitPosition += Int64(drop)
            trackConsumed(tail, drop)
        }
    }

    /// Repositions the reader at an absolute byte offset (seekable sources
    /// only): seeks the underlying source and discards all buffered state, so
    /// subsequent reads come from the new position. `bitPosition` is set to
    /// `offset * 8`, keeping it an absolute bit offset. Any partially-consumed
    /// byte tracking is reset along with the buffers.
    public mutating func reposition(toByteOffset offset: Int64) throws where Source: SeekableByteSource {
        try source.seek(toByteOffset: offset)
        bufferCount = 0
        bufferIndex = 0
        acc = 0
        accBits = 0
        partialByte = 0
        partialBits = 0
        bitPosition = offset * 8
    }
}

extension BitReader where Source: SeekableByteSource {
    /// The total length of the underlying source in bytes.
    public var sourceLength: Int64 { source.length }
}
