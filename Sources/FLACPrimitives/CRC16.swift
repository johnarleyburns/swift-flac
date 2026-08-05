// SPDX-License-Identifier: LGPL-3.0-or-later

/// The 16-bit CRC used by the FLAC frame footer (RFC 9639 §17.2): polynomial
/// `x¹⁶ + x¹⁵ + x² + x⁰` (`0x8005`), initial value `0x0000`, no reflection,
/// no final XOR. This is the CRC-16/BUYPASS variant. Table-driven; the table
/// is computed at type initialization.
public struct CRC16 {
    private static let table: [UInt16] = {
        var t = [UInt16](repeating: 0, count: 256)
        for i in 0..<256 {
            var c = UInt16(i) << 8
            for _ in 0..<8 {
                c = (c & 0x8000) != 0 ? (c << 1) ^ 0x8005 : (c << 1)
            }
            t[i] = c
        }
        return t
    }()

    /// The running CRC value.
    public private(set) var value: UInt16 = 0

    public init() {}

    /// Updates the CRC with one byte.
    public mutating func update(_ byte: UInt8) {
        value = (value << 8) ^ CRC16.table[Int((value >> 8) ^ UInt16(byte))]
    }

    /// Updates the CRC with a sequence of bytes.
    public mutating func update(_ bytes: some Sequence<UInt8>) {
        for b in bytes { update(b) }
    }
}
