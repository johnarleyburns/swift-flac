// SPDX-License-Identifier: LGPL-3.0-or-later

/// MSB-first bit writer accumulating into a growable byte buffer.
///
/// The written bytes depend only on the sequence of calls — never on chunking
/// — so output is deterministic (spec NFR-3). `alignToByte` zero-fills,
/// matching the frame-footer and inter-subframe padding rules.
public struct BitWriter {
    /// The bytes emitted so far.
    public private(set) var bytes: [UInt8] = []
    private var acc: UInt64 = 0
    private var accBits = 0
    /// Total bits written so far.
    public private(set) var bitCount: Int64 = 0

    public init() {}

    /// Writes `n` bits (0...57) of `value`, MSB-first, low bits of `value`
    /// first.
    public mutating func writeBits(_ value: UInt64, _ n: Int) {
        precondition(n >= 0 && n <= 57, "writeBits width must be in 0...57")
        if n == 0 { return }
        let masked = value & ((UInt64(1) << UInt64(n)) - 1)
        acc = (acc << UInt64(n)) | masked
        accBits += n
        bitCount += Int64(n)
        while accBits >= 8 {
            accBits -= 8
            bytes.append(UInt8((acc >> UInt64(accBits)) & 0xFF))
        }
    }

    /// Writes a wide value (up to 64 bits) by composing ≤57-bit writes.
    public mutating func writeBitsWide(_ value: UInt64, _ n: Int) {
        precondition(n >= 0 && n <= 64, "writeBitsWide width must be in 0...64")
        if n <= 57 {
            writeBits(value, n)
            return
        }
        writeBits(value >> 32, n - 32)
        writeBits(value & 0xFFFF_FFFF, 32)
    }

    /// Writes a single bit.
    @inline(__always)
    public mutating func writeBit(_ b: UInt64) { writeBits(b & 1, 1) }

    /// Writes a unary-coded value: `q` zero bits then a terminating 1 bit.
    public mutating func writeUnary(_ q: UInt64) {
        var remaining = q
        while remaining >= 32 {
            writeBits(0, 32)
            remaining -= 32
        }
        writeBits(1, Int(remaining) + 1)
    }

    /// Writes a signed value two's-complement-truncated to `n` bits.
    public mutating func writeSigned(_ value: Int64, _ n: Int) {
        precondition(n >= 1 && n <= 57, "writeSigned width must be in 1...57")
        writeBits(UInt64(bitPattern: value) & ((UInt64(1) << UInt64(n)) - 1), n)
    }

    /// Zero-fills to the next byte boundary.
    public mutating func alignToByte() {
        let rem = accBits % 8
        if rem != 0 { writeBits(0, 8 - rem) }
    }
}
