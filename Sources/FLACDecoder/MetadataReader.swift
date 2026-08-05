// SPDX-License-Identifier: LGPL-3.0-or-later
import FLACModel
import FLACPrimitives

/// Reads the metadata region of a native FLAC stream (RFC 9639 §8, §30.2):
/// the block header loop plus a parser per block type.
///
/// Structural validation happens before any length or count from the stream
/// is trusted: declared body lengths are validated against available bytes as
/// they are read (bounded allocation, spec §48), and reserved types 7–126 are
/// surfaced opaquely rather than rejected. Type 127 is forbidden (it would
/// collide with a frame sync).
public enum MetadataReader {

    /// Reads every metadata block from the reader, stopping after the
    /// last-block flag. The reader must be positioned just after the `fLaC`
    /// signature.
    public static func readAll<Source: ByteSource>(
        from r: inout BitReader<Source>
    ) throws -> [MetadataBlock] {
        var blocks: [MetadataBlock] = []
        while true {
            let isLast = try r.readBit() == 1
            let type = Int(try r.readBits(7))
            guard type != 127 else {
                throw FLACError.forbiddenPattern("metadata type 127")
            }
            let length = Int(try r.readBits(24))
            let block = try readBody(type: type, length: length, from: &r)
            blocks.append(block)
            if isLast { return blocks }
        }
    }

    private static func readBody<Source: ByteSource>(
        type: Int,
        length: Int,
        from r: inout BitReader<Source>
    ) throws -> MetadataBlock {
        switch type {
        case 0: // Streaminfo
            let body = try r.readBytes(length)
            guard length == 34 else {
                throw FLACError.invalidStreamInfo("STREAMINFO body must be 34 bytes, got \(length)")
            }
            return .streamInfo(try parseStreamInfo(body))
        case 1: // Padding
            try r.skipBytes(length)
            return .padding(byteCount: length)
        case 2: // Application
            var body = try r.readBytes(length)
            guard body.count >= 4 else {
                throw FLACError.invalidStreamInfo("APPLICATION body must be at least 4 bytes")
            }
            var id: UInt32 = 0
            for byte in body.prefix(4) {
                id = (id << 8) | UInt32(byte)
            }
            body.removeFirst(4)
            return .application(id: id, data: body)
        case 3: // Seek table
            guard length % 18 == 0 else {
                throw FLACError.invalidStreamInfo("SEEKTABLE length \(length) is not a multiple of 18")
            }
            let body = try r.readBytes(length)
            var points: [SeekPoint] = []
            points.reserveCapacity(length / 18)
            for offset in stride(from: 0, to: length, by: 18) {
                points.append(SeekPoint(
                    sampleNumber: readBigEndian64(body, offset),
                    byteOffset: readBigEndian64(body, offset + 8),
                    frameSamples: UInt16(
                        truncatingIfNeeded: UInt64(body[offset + 16]) << 8 | UInt64(body[offset + 17])
                    )
                ))
            }
            return .seekTable(SeekTable(points: points))
        case 4: // Vorbis comment
            return .vorbisComment(try parseVorbisComment(try r.readBytes(length)))
        case 5: // Cue sheet
            return .cueSheet(try parseCueSheet(try r.readBytes(length)))
        case 6: // Picture
            return .picture(try parsePicture(try r.readBytes(length)))
        default: // Reserved types 7–126, preserved opaquely.
            return .reserved(type: type, data: try r.readBytes(length))
        }
    }

    // MARK: - STREAMINFO

    /// Parses the 34-byte STREAMINFO body (RFC 9639 §8.2) and validates the
    /// ranges a conformant stream must satisfy.
    public static func parseStreamInfo(_ body: [UInt8]) throws -> StreamInfo {
        var reader = BitReader(InMemorySource(body))
        let minBlockSize = Int(try reader.readBitsWide(16))
        let maxBlockSize = Int(try reader.readBitsWide(16))
        let minFrameSize = Int(try reader.readBitsWide(24))
        let maxFrameSize = Int(try reader.readBitsWide(24))
        let sampleRate = Int(try reader.readBitsWide(20))
        let channelCount = Int(try reader.readBitsWide(3)) + 1
        let bitDepth = Int(try reader.readBitsWide(5)) + 1
        let totalSamples = Int64(bitPattern: try reader.readBitsWide(36))
        let md5 = try reader.readBytes(16)

        guard minBlockSize >= 16 else {
            throw FLACError.forbiddenPattern("block size < 16")
        }
        guard maxBlockSize >= 16 else {
            throw FLACError.forbiddenPattern("block size < 16")
        }
        guard minBlockSize <= maxBlockSize else {
            throw FLACError.invalidStreamInfo("min block size \(minBlockSize) > max \(maxBlockSize)")
        }
        guard (1...8).contains(channelCount) else {
            throw FLACError.invalidStreamInfo("channel count \(channelCount) out of 1...8")
        }
        guard (4...32).contains(bitDepth) else {
            throw FLACError.invalidStreamInfo("bit depth \(bitDepth) out of 4...32")
        }

        return StreamInfo(
            minBlockSize: minBlockSize,
            maxBlockSize: maxBlockSize,
            minFrameSize: minFrameSize,
            maxFrameSize: maxFrameSize,
            sampleRate: sampleRate,
            channelCount: channelCount,
            bitDepth: bitDepth,
            totalSamples: totalSamples,
            md5: md5
        )
    }

    // MARK: - VORBIS_COMMENT

    /// Parses a VORBIS_COMMENT body. Its length fields are the format's one
    /// little-endian exception (RFC 9639 §8.6).
    public static func parseVorbisComment(_ body: [UInt8]) throws -> VorbisComment {
        var reader = BitReader(InMemorySource(body))
        let vendorLength = Int(try readLittleEndian32(from: &reader))
        let vendorBytes = try reader.readBytes(vendorLength)
        let vendor = String(decoding: vendorBytes, as: UTF8.self)
        let fieldCount = Int(try readLittleEndian32(from: &reader))

        var comment = VorbisComment(vendor: vendor)
        for _ in 0..<fieldCount {
            let fieldLength = Int(try readLittleEndian32(from: &reader))
            let fieldBytes = try reader.readBytes(fieldLength)
            guard let equals = fieldBytes.firstIndex(of: 0x3D) else {
                throw FLACError.invalidStreamInfo("VORBIS_COMMENT field without '='")
            }
            let nameBytes = fieldBytes[..<equals]
            let value = String(decoding: fieldBytes[(equals + 1)...], as: UTF8.self)
            guard isValidFieldName(nameBytes) else {
                throw FLACError.invalidStreamInfo("VORBIS_COMMENT field name not printable ASCII minus '='")
            }
            comment.set(String(decoding: nameBytes, as: UTF8.self), value)
        }
        return comment
    }

    private static func isValidFieldName(_ bytes: ArraySlice<UInt8>) -> Bool {
        !bytes.isEmpty && bytes.allSatisfy { $0 >= 0x20 && $0 <= 0x7E && $0 != 0x3D }
    }

    // MARK: - CUESHEET

    /// Parses a CUESHEET body (RFC 9639 §8.7). Read-only in v1.
    public static func parseCueSheet(_ body: [UInt8]) throws -> CueSheet {
        var reader = BitReader(InMemorySource(body))

        let catalogBytes = try reader.readBytes(128)
        var catalog = ""
        for byte in catalogBytes {
            if byte == 0 { break }
            catalog.append(Character(UnicodeScalar(byte)))
        }
        let leadInSamples = try reader.readBitsWide(64)
        let isCDDA = try reader.readBit() == 1
        try reader.skipBits(7 + 258 * 8)
        let trackCount = Int(try reader.readBitsWide(8))

        var tracks: [CueSheet.Track] = []
        tracks.reserveCapacity(trackCount)
        for _ in 0..<trackCount {
            let offset = try reader.readBitsWide(64)
            let number = Int(try reader.readBitsWide(8))
            let isrcBytes = try reader.readBytes(12)
            var isrc = ""
            for byte in isrcBytes {
                isrc.append(Character(UnicodeScalar(byte)))
            }
            let isAudio = try reader.readBit() == 1
            let preEmphasis = try reader.readBit() == 1
            try reader.skipBits(6 + 13 * 8)
            let indexCount = Int(try reader.readBitsWide(8))
            var indexPoints: [CueSheet.Track.IndexPoint] = []
            indexPoints.reserveCapacity(indexCount)
            for _ in 0..<indexCount {
                let indexOffset = try reader.readBitsWide(64)
                let indexNumber = Int(try reader.readBitsWide(8))
                try reader.skipBits(3 * 8)
                indexPoints.append(.init(offset: indexOffset, number: indexNumber))
            }
            tracks.append(.init(
                offset: offset,
                number: number,
                isrc: isrc,
                isAudio: isAudio,
                preEmphasis: preEmphasis,
                indexPoints: indexPoints
            ))
        }
        return CueSheet(
            catalogNumber: catalog,
            leadInSamples: leadInSamples,
            isCDDA: isCDDA,
            tracks: tracks
        )
    }

    // MARK: - PICTURE

    /// Parses a PICTURE body (RFC 9639 §8.8).
    public static func parsePicture(_ body: [UInt8]) throws -> Picture {
        var reader = BitReader(InMemorySource(body))
        let type = Int(try reader.readBitsWide(32))
        let mediaType = String(decoding: try reader.readBytes(Int(try reader.readBitsWide(32))), as: UTF8.self)
        let description = String(decoding: try reader.readBytes(Int(try reader.readBitsWide(32))), as: UTF8.self)
        let width = Int(try reader.readBitsWide(32))
        let height = Int(try reader.readBitsWide(32))
        let colorDepth = Int(try reader.readBitsWide(32))
        let colorsUsed = Int(try reader.readBitsWide(32))
        let data = try reader.readBytes(Int(try reader.readBitsWide(32)))
        return Picture(
            type: type,
            mediaType: mediaType,
            description: description,
            width: width,
            height: height,
            colorDepth: colorDepth,
            colorsUsed: colorsUsed,
            data: data
        )
    }

    // MARK: - Helpers

    /// Reads a little-endian `u(32)` — the VORBIS_COMMENT endianness
    /// exception (RFC 9639 §8.6).
    private static func readLittleEndian32(from r: inout BitReader<InMemorySource>) throws -> UInt32 {
        let bytes = try r.readBytes(4)
        return UInt32(bytes[0])
            | UInt32(bytes[1]) << 8
            | UInt32(bytes[2]) << 16
            | UInt32(bytes[3]) << 24
    }

    private static func readBigEndian64(_ bytes: [UInt8], _ offset: Int) -> UInt64 {
        var value: UInt64 = 0
        for i in 0..<8 {
            value = (value << 8) | UInt64(bytes[offset + i])
        }
        return value
    }
}
