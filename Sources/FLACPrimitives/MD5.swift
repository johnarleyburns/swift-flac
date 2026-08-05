// SPDX-License-Identifier: LGPL-3.0-or-later

/// A from-scratch MD5 (RFC 1321) with a streaming `update`/`finalize` API, so
/// `FLACPrimitives` needs no `Foundation` or `Crypto`. Used solely as the
/// format's integrity check for STREAMINFO, never as a security primitive.
///
/// Determinism: the digest depends only on the fed bytes; the constant tables
/// are hard-coded RFC 1321 values rather than recomputed from `sin`, keeping
/// output identical across platforms (spec NFR-3).
public struct MD5 {
    private var a0: UInt32 = 0x67452301
    private var b0: UInt32 = 0xEFCDAB89
    private var c0: UInt32 = 0x98BADCFE
    private var d0: UInt32 = 0x10325476
    private var pending: [UInt8] = []
    private var totalBits: UInt64 = 0

    public init() {}

    /// The 64 round constants from RFC 1321 §3.4.
    private static let k: [UInt32] = [
        0xd76aa478, 0xe8c7b756, 0x242070db, 0xc1bdceee,
        0xf57c0faf, 0x4787c62a, 0xa8304613, 0xfd469501,
        0x698098d8, 0x8b44f7af, 0xffff5bb1, 0x895cd7be,
        0x6b901122, 0xfd987193, 0xa679438e, 0x49b40821,
        0xf61e2562, 0xc040b340, 0x265e5a51, 0xe9b6c7aa,
        0xd62f105d, 0x02441453, 0xd8a1e681, 0xe7d3fbc8,
        0x21e1cde6, 0xc33707d6, 0xf4d50d87, 0x455a14ed,
        0xa9e3e905, 0xfcefa3f8, 0x676f02d9, 0x8d2a4c8a,
        0xfffa3942, 0x8771f681, 0x6d9d6122, 0xfde5380c,
        0xa4beea44, 0x4bdecfa9, 0xf6bb4b60, 0xbebfbc70,
        0x289b7ec6, 0xeaa127fa, 0xd4ef3085, 0x04881d05,
        0xd9d4d039, 0xe6db99e5, 0x1fa27cf8, 0xc4ac5665,
        0xf4292244, 0x432aff97, 0xab9423a7, 0xfc93a039,
        0x655b59c3, 0x8f0ccc92, 0xffeff47d, 0x85845dd1,
        0x6fa87e4f, 0xfe2ce6e0, 0xa3014314, 0x4e0811a1,
        0xf7537e82, 0xbd3af235, 0x2ad7d2bb, 0xeb86d391,
    ]

    /// The per-round shift amounts from RFC 1321 §3.4.
    private static let s: [Int] = [
        7, 12, 17, 22, 7, 12, 17, 22, 7, 12, 17, 22, 7, 12, 17, 22,
        5, 9, 14, 20, 5, 9, 14, 20, 5, 9, 14, 20, 5, 9, 14, 20,
        4, 11, 16, 23, 4, 11, 16, 23, 4, 11, 16, 23, 4, 11, 16, 23,
        6, 10, 15, 21, 6, 10, 15, 21, 6, 10, 15, 21, 6, 10, 15, 21,
    ]

    /// Feeds bytes into the digest.
    public mutating func update(_ bytes: UnsafeRawBufferPointer) {
        guard bytes.count > 0 else { return }
        totalBits += UInt64(bytes.count) * 8
        pending.append(contentsOf: bytes.bindMemory(to: UInt8.self))
        while pending.count >= 64 {
            let block = Array(pending[0..<64])
            self.processBlock(block)
            pending.removeFirst(64)
        }
    }

    /// Feeds bytes into the digest.
    public mutating func update(_ bytes: [UInt8]) {
        bytes.withUnsafeBytes { update($0) }
    }

    /// Returns the 16-byte digest and resets the hasher to its initial state.
    public mutating func finalize() -> [UInt8] {
        let bitLength = totalBits
        pending.append(0x80)
        while pending.count % 64 != 56 {
            pending.append(0)
        }
        var lenBytes = [UInt8]()
        var bits = bitLength
        for _ in 0..<8 {
            lenBytes.append(UInt8(bits & 0xFF))
            bits >>= 8
        }
        pending.append(contentsOf: lenBytes)
        while pending.count >= 64 {
            let block = Array(pending[0..<64])
            self.processBlock(block)
            pending.removeFirst(64)
        }

        var digest = [UInt8]()
        for v in [a0, b0, c0, d0] {
            for shift in stride(from: 0, to: 32, by: 8) {
                digest.append(UInt8((v >> UInt32(shift)) & 0xFF))
            }
        }
        self = MD5()
        return digest
    }

    @inline(__always)
    private static func rotl(_ x: UInt32, _ n: Int) -> UInt32 {
        (x << UInt32(n)) | (x >> UInt32(32 - n))
    }

    private mutating func processBlock(_ block: [UInt8]) {
        var x = [UInt32](repeating: 0, count: 16)
        for i in 0..<16 {
            let base = i * 4
            x[i] = UInt32(block[base])
                | (UInt32(block[base + 1]) << 8)
                | (UInt32(block[base + 2]) << 16)
                | (UInt32(block[base + 3]) << 24)
        }

        var a = a0, b = b0, c = c0, d = d0
        for i in 0..<64 {
            var f: UInt32
            var g: Int
            switch i / 16 {
            case 0:
                f = (b & c) | (~b & d)
                g = i
            case 1:
                f = (d & b) | (~d & c)
                g = (5 * i + 1) % 16
            case 2:
                f = b ^ c ^ d
                g = (3 * i + 5) % 16
            default:
                f = c ^ (b | ~d)
                g = (7 * i) % 16
            }
            let fTemp = d
            d = c
            c = b
            b = b &+ MD5.rotl(a &+ f &+ MD5.k[i] &+ x[g], MD5.s[i])
            a = fTemp
        }
        a0 = a0 &+ a
        b0 = b0 &+ b
        c0 = c0 &+ c
        d0 = d0 &+ d
    }
}

extension [UInt8] {
    /// Hex-encoded string of the bytes, lower-case. Test/diagnostic helper.
    public var hexString: String {
        let digits = Array("0123456789abcdef".utf8)
        var out = ""
        out.reserveCapacity(count * 2)
        for byte in self {
            out.append(Character(UnicodeScalar(digits[Int(byte >> 4)])))
            out.append(Character(UnicodeScalar(digits[Int(byte & 0x0F)])))
        }
        return out
    }
}
