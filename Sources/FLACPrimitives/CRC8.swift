// SPDX-License-Identifier: LGPL-3.0-or-later

/// The 8-bit CRC used by the FLAC frame header (RFC 9639 §17.1): polynomial
/// `x⁸ + x² + x¹ + x⁰` (`0x07`), initial value `0x00`, no reflection, no
/// final XOR. Table-driven; the table is computed at type initialization.
public struct CRC8 {
    private static let table: [UInt8] = {
        var t = [UInt8](repeating: 0, count: 256)
        for i in 0..<256 {
            var c = UInt8(i)
            for _ in 0..<8 {
                c = (c & 0x80) != 0 ? (c << 1) ^ 0x07 : (c << 1)
            }
            t[i] = c
        }
        return t
    }()

    /// The running CRC value.
    public private(set) var value: UInt8 = 0

    public init() {}

    /// Updates the CRC with one byte.
    public mutating func update(_ byte: UInt8) {
        value = CRC8.table[Int(value ^ byte)]
    }

    /// Updates the CRC with a sequence of bytes.
    public mutating func update(_ bytes: some Sequence<UInt8>) {
        for b in bytes { update(b) }
    }
}
