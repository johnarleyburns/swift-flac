// SPDX-License-Identifier: LGPL-3.0-or-later
import FLACModel
import FLACPrimitives

/// Metadata serialization (spec §30.3): each block body plus the 4-byte block
/// header (last-flag, type, length). Used by `FLACStreamEncoder` to assemble
/// the metadata region.
enum MetadataWriter {

    /// The 4-byte block header: last-flag(1), type(7), length(24).
    static func blockHeader(type: Int, length: Int, isLast: Bool) -> [UInt8] {
        var w = BitWriter()
        w.writeBit(isLast ? 1 : 0)
        w.writeBits(UInt64(type), 7)
        w.writeBits(UInt64(length), 24)
        return w.bytes
    }

    /// The 34-byte STREAMINFO body (RFC 9639 §8.2).
    static func streamInfoBody(_ info: StreamInfo) -> [UInt8] {
        var w = BitWriter()
        w.writeBits(UInt64(info.minBlockSize), 16)
        w.writeBits(UInt64(info.maxBlockSize), 16)
        w.writeBits(UInt64(info.minFrameSize), 24)
        w.writeBits(UInt64(info.maxFrameSize), 24)
        w.writeBits(UInt64(info.sampleRate), 20)
        w.writeBits(UInt64(info.channelCount - 1), 3)
        w.writeBits(UInt64(info.bitDepth - 1), 5)
        w.writeBits(UInt64(bitPattern: info.totalSamples), 36)
        for byte in info.md5 { w.writeBits(UInt64(byte), 8) }
        return w.bytes
    }

    /// The SEEKTABLE body: 18 bytes per point (RFC 9639 §8.5).
    static func seekTableBody(_ table: SeekTable) -> [UInt8] {
        var w = BitWriter()
        for point in table.points {
            w.writeBitsWide(point.sampleNumber, 64)
            w.writeBitsWide(point.byteOffset, 64)
            w.writeBits(UInt64(point.frameSamples), 16)
        }
        return w.bytes
    }

    /// The VORBIS_COMMENT body (RFC 9639 §8.6): the format's little-endian
    /// length exception, vendor string, then `NAME=value` fields.
    static func vorbisCommentBody(_ comment: VorbisComment) -> [UInt8] {
        var out = [UInt8]()
        let vendor = Array(comment.vendor.utf8)
        out.append(contentsOf: littleEndian32(UInt32(vendor.count)))
        out.append(contentsOf: vendor)
        let fields = comment.fields
        out.append(contentsOf: littleEndian32(UInt32(fields.count)))
        for field in fields {
            let bytes = Array("\(field.name)=\(field.value)".utf8)
            out.append(contentsOf: littleEndian32(UInt32(bytes.count)))
            out.append(contentsOf: bytes)
        }
        return out
    }

    /// The PICTURE body (RFC 9639 §8.8, Table 12).
    static func pictureBody(_ picture: Picture) -> [UInt8] {
        var out = [UInt8]()
        out.append(contentsOf: bigEndian32(UInt32(picture.type)))
        let media = Array(picture.mediaType.utf8)
        out.append(contentsOf: bigEndian32(UInt32(media.count)))
        out.append(contentsOf: media)
        let description = Array(picture.description.utf8)
        out.append(contentsOf: bigEndian32(UInt32(description.count)))
        out.append(contentsOf: description)
        out.append(contentsOf: bigEndian32(UInt32(picture.width)))
        out.append(contentsOf: bigEndian32(UInt32(picture.height)))
        out.append(contentsOf: bigEndian32(UInt32(picture.colorDepth)))
        out.append(contentsOf: bigEndian32(UInt32(picture.colorsUsed)))
        out.append(contentsOf: bigEndian32(UInt32(picture.data.count)))
        out.append(contentsOf: picture.data)
        return out
    }

    /// The PADDING body: `count` zero bytes.
    static func paddingBody(_ count: Int) -> [UInt8] {
        [UInt8](repeating: 0, count: count)
    }

    // MARK: - Little helpers

    private static func littleEndian32(_ value: UInt32) -> [UInt8] {
        [UInt8(value & 0xFF), UInt8((value >> 8) & 0xFF),
         UInt8((value >> 16) & 0xFF), UInt8((value >> 24) & 0xFF)]
    }

    private static func bigEndian32(_ value: UInt32) -> [UInt8] {
        [UInt8((value >> 24) & 0xFF), UInt8((value >> 16) & 0xFF),
         UInt8((value >> 8) & 0xFF), UInt8(value & 0xFF)]
    }
}
