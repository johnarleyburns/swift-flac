// SPDX-License-Identifier: LGPL-3.0-or-later

/// A pull source of bytes for decoding. The codec never assumes files; callers
/// supply byte plumbing, and the package optionally provides file-backed
/// conformances in the `FLACIO` target.
public protocol ByteSource {
    /// Fill up to `buffer.count` bytes of `buffer`; return the number of bytes
    /// read. A return of `0` means end of stream. Partial reads are legal: the
    /// caller loops until it has what it needs or receives `0`.
    mutating func read(into buffer: UnsafeMutableRawBufferPointer) throws -> Int
}

/// A `ByteSource` that can also seek, required for seek-table-accelerated
/// decoding (`FLACSeekableDecoder`).
public protocol SeekableByteSource: ByteSource {
    /// Total length of the source in bytes.
    var length: Int64 { get }
    /// The current absolute read position in bytes.
    var byteOffset: Int64 { get }
    /// Move the read position to an absolute byte offset.
    mutating func seek(toByteOffset offset: Int64) throws
}
