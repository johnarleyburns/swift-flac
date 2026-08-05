// SPDX-License-Identifier: LGPL-3.0-or-later

/// A metadata block as parsed from (or to be written to) a stream. Unknown
/// (reserved) block types 7–126 are surfaced as `.reserved`, never errors.
public enum MetadataBlock: Sendable, Equatable {
    case streamInfo(StreamInfo)
    case padding(byteCount: Int)
    case application(id: UInt32, data: [UInt8])
    case seekTable(SeekTable)
    case vorbisComment(VorbisComment)
    case cueSheet(CueSheet)
    case picture(Picture)
    /// Reserved types 7–126, preserved opaquely.
    case reserved(type: Int, data: [UInt8])

    /// The on-wire body length in bytes of this block.
    public var bodyLength: Int {
        switch self {
        case .streamInfo: return 34
        case .padding(let byteCount): return byteCount
        case .application(_, let data): return 4 + data.count
        case .seekTable(let table): return 18 * table.points.count
        case .vorbisComment(let comment): return VorbisCommentSerialization.length(of: comment)
        case .cueSheet: return 0 // not authorable in v1; the writer refuses it
        case .picture(let picture): return PictureSerialization.length(of: picture)
        case .reserved(_, let data): return data.count
        }
    }

    /// The on-wire block type code (0–126).
    public var typeCode: Int {
        switch self {
        case .streamInfo: return 0
        case .padding: return 1
        case .application: return 2
        case .seekTable: return 3
        case .vorbisComment: return 4
        case .cueSheet: return 5
        case .picture: return 6
        case .reserved(let type, _): return type
        }
    }
}

/// Pure-length helpers for the two blocks whose bodies are size-variable and
/// non-trivial. Kept internal to the model; the actual serializers live in the
/// encoder/decoder targets.
enum VorbisCommentSerialization {
    static func length(of comment: VorbisComment) -> Int {
        let vendorLen = 4 + comment.vendor.utf8.count
        let fieldsLen = comment.fields.reduce(0) {
            $0 + 4 + $1.name.utf8.count + 1 + $1.value.utf8.count
        }
        return vendorLen + 4 + fieldsLen
    }
}

enum PictureSerialization {
    static func length(of picture: Picture) -> Int {
        4
            + 4 + picture.mediaType.utf8.count
            + 4 + picture.description.utf8.count
            + 4 + 4 + 4 + 4
            + 4 + picture.data.count
    }
}
