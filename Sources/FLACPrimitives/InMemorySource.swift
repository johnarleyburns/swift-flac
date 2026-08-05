// SPDX-License-Identifier: LGPL-3.0-or-later

/// An in-memory `SeekableByteSource` backed by a `[UInt8]`. Used by tests and
/// for small payloads; the file-backed variant lives in `FLACIO`.
public struct InMemorySource: SeekableByteSource {
    private let bytes: [UInt8]
    private var position: Int = 0

    public init(_ bytes: [UInt8]) {
        self.bytes = bytes
    }

    public var length: Int64 { Int64(bytes.count) }
    public var byteOffset: Int64 { Int64(position) }

    public mutating func read(into buffer: UnsafeMutableRawBufferPointer) throws -> Int {
        guard position < bytes.count else { return 0 }
        let count = Swift.min(buffer.count, bytes.count - position)
        buffer.copyBytes(from: bytes[position..<(position + count)])
        position += count
        return count
    }

    public mutating func seek(toByteOffset offset: Int64) throws {
        guard offset >= 0, offset <= Int64(bytes.count) else {
            throw FLACError.seekOutOfRange
        }
        position = Int(offset)
    }
}
