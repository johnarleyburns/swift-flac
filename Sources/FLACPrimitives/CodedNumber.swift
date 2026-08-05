// SPDX-License-Identifier: LGPL-3.0-or-later

/// Encodes a frame's coded number (RFC 9639 §9.1.5) as extended UTF-8: a
/// UTF-8-like variable-length code extended to 36 bits unencoded / 7 bytes
/// encoded. Frame numbers additionally must fit 31 bits / 6 bytes.
///
/// Layout (Table 18):
///
/// | Value range (hex) | Octet sequence |
/// |---|---|
/// | 0000 0000 0000 – 0000 0000 007F | `0xxxxxxx` |
/// | 0000 0000 0080 – 0000 0000 07FF | `110xxxxx 10xxxxxx` |
/// | 0000 0000 0800 – 0000 0000 FFFF | `1110xxxx 10xxxxxx 10xxxxxx` |
/// | 0000 0001 0000 – 0000 001F FFFF | `11110xxx …` |
/// | 0000 0020 0000 – 0000 03FF FFFF | `111110xx …` |
/// | 0000 0400 0000 – 0000 7FFF FFFF | `1111110x …` |
/// | 0000 8000 0000 – 000F FFFF FFFF | `11111110 10xxxxxx …×6` |
public func writeCodedNumber(_ value: UInt64, into w: inout BitWriter) {
    switch value {
    case 0...0x7F:
        w.writeBits(value, 8)
    case 0x80...0x7FF:
        writeExtended(value, lead: 0xC0, contCount: 1, into: &w)
    case 0x800...0xFFFF:
        writeExtended(value, lead: 0xE0, contCount: 2, into: &w)
    case 0x1_0000...0x1F_FFFF:
        writeExtended(value, lead: 0xF0, contCount: 3, into: &w)
    case 0x20_0000...0x3FF_FFFF:
        writeExtended(value, lead: 0xF8, contCount: 4, into: &w)
    case 0x400_0000...0x7FFF_FFFF:
        writeExtended(value, lead: 0xFC, contCount: 5, into: &w)
    default:
        writeExtended(value, lead: 0xFE, contCount: 6, into: &w)
    }
}

private func writeExtended(_ value: UInt64, lead: UInt64, contCount: Int, into w: inout BitWriter) {
    let dataBitsInLead = 6 - contCount
    if dataBitsInLead > 0 {
        let leadData = (value >> UInt64(6 * contCount)) & ((1 << UInt64(dataBitsInLead)) - 1)
        w.writeBits(lead | leadData, 8)
    } else {
        w.writeBits(lead, 8)
    }
    var shift = 6 * (contCount - 1)
    for _ in 0..<contCount {
        let six = (value >> UInt64(shift)) & 0x3F
        w.writeBits(0x80 | six, 8)
        shift -= 6
    }
}

/// Decodes a coded number (extended UTF-8) from the reader. Throws
/// `invalidFrameHeader` on malformed sequences (bad continuation prefixes,
/// more than 7 bytes, or a lead byte that is itself a continuation).
public func readCodedNumber(from r: inout BitReader<some ByteSource>) throws -> UInt64 {
    let lead = try r.readByte()
    let ones = lead.leadingOnes
    switch ones {
    case 0:
        return UInt64(lead & 0x7F)
    case 1:
        throw FLACError.invalidFrameHeader("coded number: lead byte is a continuation")
    case 2...7:
        let contCount = ones - 1
        let dataBitsInLead = 6 - contCount
        var value = UInt64(lead & ((1 << UInt8(dataBitsInLead)) - 1))
        for _ in 0..<contCount {
            let cont = try r.readByte()
            guard cont & 0xC0 == 0x80 else {
                throw FLACError.invalidFrameHeader("coded number: bad continuation byte")
            }
            value = (value << 6) | UInt64(cont & 0x3F)
        }
        return value
    default:
        throw FLACError.invalidFrameHeader("coded number: more than 7 bytes")
    }
}

private extension UInt8 {
    /// Count of leading 1 bits (0...8).
    var leadingOnes: Int {
        var v = self
        var count = 0
        while v & 0x80 != 0 {
            count += 1
            v <<= 1
            if count == 8 { break }
        }
        return count
    }
}
