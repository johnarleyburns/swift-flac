// SPDX-License-Identifier: LGPL-3.0-or-later

/// The frame-header code tables (RFC 9639 §9.1.1–§9.1.4, Tables 14–17) as
/// lookup functions. Shared by the decoder (code → value) and the encoder
/// (value → code), so the tables live in the model layer.
///
/// The four tables in brief:
///
/// | Block-size code | Block size |
/// |---|---|
/// | 0b0000 | Reserved |
/// | 0b0001 | 192 |
/// | 0b0010–0b0101 | 144 × 2^v |
/// | 0b0110 | Uncommon, stored later as u(8) |
/// | 0b0111 | Uncommon, stored later as u(16) |
/// | 0b1000–0b1111 | 2^v |
///
/// | Sample-rate code | Sample rate |
/// |---|---|
/// | 0b0000 | From STREAMINFO |
/// | 0b0001–0b1011 | 88.2k, 176.4k, 192k, 8k, 16k, 22.05k, 24k, 32k, 44.1k, 48k, 96k |
/// | 0b1100 | Uncommon, u(8) kHz |
/// | 0b1101 | Uncommon, u(16) Hz |
/// | 0b1110 | Uncommon, u(16) Hz÷10 |
/// | 0b1111 | Forbidden |
///
/// | Channel code | Assignment |
/// |---|---|
/// | 0b0000 | Mono |
/// | 0b0001 | 2 independent |
/// | 0b0010–0b0111 | 3–8 independent |
/// | 0b1000 | Left-side |
/// | 0b1001 | Side-right |
/// | 0b1010 | Mid-side |
/// | 0b1011–0b1111 | Reserved |
///
/// | Bit-depth code | Depth |
/// |---|---|
/// | 0b000 | From STREAMINFO |
/// | 0b001 | 8 |
/// | 0b010 | 12 |
/// | 0b011 | Reserved |
/// | 0b100 | 16 |
/// | 0b101 | 20 |
/// | 0b110 | 24 |
/// | 0b111 | 32 |
public enum FrameCoding {
    /// The maximum block size representable in the uncommon `u(16)` form and
    /// in STREAMINFO.
    public static let maxBlockSize = 65_535

    /// Resolves a block-size code to a block size, or `nil` for the reserved
    /// code `0b0000`. Codes `0b0110`/`0b0111` (uncommon, stored later) return
    /// `nil`; callers must read the stored value and use
    /// `uncommonBlockSize(storedValue:bits:)` instead.
    public static func blockSize(fromCode code: Int) -> Int? {
        switch code {
        case 0b0001: return 192
        case 0b0010...0b0101: return 144 * (1 << code)
        case 0b1000...0b1111: return 1 << code
        default: return nil
        }
    }

    /// The block-size code for a size representable by a common code, else
    /// `nil` (callers fall back to the uncommon 8-/16-bit forms).
    public static func blockSizeCode(for size: Int) -> Int? {
        if size == 192 { return 0b0001 }
        if size >= 144, size <= 2304, size % 144 == 0 {
            var v = 2
            while v <= 5 {
                if 144 * (1 << v) == size { return v }
                v += 1
            }
        }
        if size >= 256, size <= 32768, size.nonzeroBitCount == 1 {
            var v = 8
            while v <= 15 {
                if 1 << v == size { return v }
                v += 1
            }
        }
        return nil
    }

    /// Computes a stored uncommon block size: `stored + 1` for 8-bit (0...254)
    /// or 16-bit (0...65534) storage. Returns `nil` when the stored value is
    /// 65535 — the forbidden block size 65536 (RFC 9639 §9.1.6).
    public static func uncommonBlockSize(storedValue: Int, bits: Int) -> Int? {
        precondition(bits == 8 || bits == 16)
        if storedValue == 65_535 { return nil }
        return storedValue + 1
    }

    /// Resolves a sample-rate code to a sample rate in Hz, or `nil` for the
    /// codes that do not carry the value directly (`0b0000` from STREAMINFO,
    /// `0b1100`–`0b1110` uncommon, `0b1111` forbidden).
    public static func sampleRate(fromCode code: Int) -> Int? {
        switch code {
        case 0b0001: return 88_200
        case 0b0010: return 176_400
        case 0b0011: return 192_000
        case 0b0100: return 8_000
        case 0b0101: return 16_000
        case 0b0110: return 22_050
        case 0b0111: return 24_000
        case 0b1000: return 32_000
        case 0b1001: return 44_100
        case 0b1010: return 48_000
        case 0b1011: return 96_000
        default: return nil
        }
    }

    /// The sample-rate code for a rate representable by a common code, else
    /// `nil` (callers fall back to the uncommon forms).
    public static func sampleRateCode(for rate: Int) -> Int? {
        switch rate {
        case 88_200: return 0b0001
        case 176_400: return 0b0010
        case 192_000: return 0b0011
        case 8_000: return 0b0100
        case 16_000: return 0b0101
        case 22_050: return 0b0110
        case 24_000: return 0b0111
        case 32_000: return 0b1000
        case 44_100: return 0b1001
        case 48_000: return 0b1010
        case 96_000: return 0b1011
        default: return nil
        }
    }

    /// How an uncommon sample-rate code must be read.
    public enum UncommonRate: Sendable, Equatable {
        /// u(8) stored value × 1000 Hz.
        case kilohertz
        /// u(16) stored value in Hz.
        case hertz
        /// u(16) stored value × 10 Hz.
        case hertzPerTen
    }

    /// The uncommon rate mode for a code, or `nil` for codes that carry the
    /// value directly (or are forbidden).
    public static func uncommonRateCode(_ code: Int) -> UncommonRate? {
        switch code {
        case 0b1100: return .kilohertz
        case 0b1101: return .hertz
        case 0b1110: return .hertzPerTen
        default: return nil
        }
    }

    /// Resolves a channel code to a channel assignment, or `nil` for the
    /// reserved codes `0b1011`–`0b1111`.
    public static func channelAssignment(fromCode code: Int) -> ChannelAssignment? {
        switch code {
        case 0b0000: return .mono
        case 0b0001: return .independent(channelCount: 2)
        case 0b0010...0b0111: return .independent(channelCount: code + 1)
        case 0b1000: return .leftSide
        case 0b1001: return .sideRight
        case 0b1010: return .midSide
        default: return nil
        }
    }

    /// The channel code for an assignment, or `nil` if none exists.
    public static func channelAssignmentCode(for assignment: ChannelAssignment) -> Int? {
        switch assignment {
        case .mono: return 0b0000
        case .independent(let count):
            guard count >= 1 && count <= 8 else { return nil }
            return count - 1
        case .leftSide: return 0b1000
        case .sideRight: return 0b1001
        case .midSide: return 0b1010
        }
    }

    /// Resolves a bit-depth code to a bit depth, or `nil` for the codes that
    /// do not carry the value directly (`0b000` from STREAMINFO, `0b011`
    /// reserved).
    public static func bitDepth(fromCode code: Int) -> Int? {
        switch code {
        case 0b001: return 8
        case 0b010: return 12
        case 0b100: return 16
        case 0b101: return 20
        case 0b110: return 24
        case 0b111: return 32
        default: return nil
        }
    }

    /// The bit-depth code for a depth representable by a common code, else
    /// `nil` (depths without a code must defer to STREAMINFO).
    public static func bitDepthCode(for depth: Int) -> Int? {
        switch depth {
        case 8: return 0b001
        case 12: return 0b010
        case 16: return 0b100
        case 20: return 0b101
        case 24: return 0b110
        case 32: return 0b111
        default: return nil
        }
    }
}
