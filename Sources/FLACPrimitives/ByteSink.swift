// SPDX-License-Identifier: LGPL-3.0-or-later

/// A destination for encoded bytes. The codec never assumes files; callers
/// supply byte plumbing, and the package optionally provides file-backed
/// conformances in the `FLACIO` target.
public protocol ByteSink {
    /// Append the given bytes to the sink.
    ///
    /// The sink may partially buffer, but by the time the enclosing encode
    /// finishes it must have accepted every byte. Implementations MUST be
    /// deterministic: the same write sequence produces the same bytes.
    mutating func write(_ bytes: UnsafeRawBufferPointer) throws
}

/// A `ByteSink` that also supports absolute seeking, enabling the encoder's
/// in-place STREAMINFO/SEEKTABLE backfill strategy (spec §38.1 strategy A).
public protocol SeekableByteSink: ByteSink {
    /// The current absolute write position in bytes.
    var byteOffset: Int64 { get }
    /// Move the write position to an absolute byte offset. Subsequent writes
    /// overwrite existing bytes at that position.
    mutating func seek(toByteOffset offset: Int64) throws
}
