// SPDX-License-Identifier: LGPL-3.0-or-later

/// An in-memory `SeekableByteSink` backed by a `[UInt8]`. Writing past the end
/// appends; writing at a position inside the existing bytes overwrites them.
/// Used by tests and for small payloads; the file-backed variant lives in
/// `FLACIO`.
public struct InMemorySink: SeekableByteSink {
    public private(set) var bytes: [UInt8] = []
    private var position: Int = 0

    public init() {}

    public var byteOffset: Int64 { Int64(position) }

    public mutating func write(_ data: UnsafeRawBufferPointer) throws {
        let count = data.count
        guard count > 0 else { return }
        let ptr = data.bindMemory(to: UInt8.self)
        let end = position + count
        let overlap = Swift.min(count, Swift.max(0, bytes.count - position))
        if overlap > 0 {
            bytes.withUnsafeMutableBufferPointer { dst in
                (dst.baseAddress! + position).update(from: ptr.baseAddress!, count: overlap)
            }
        }
        for i in overlap..<count {
            bytes.append(ptr[i])
        }
        position = end
    }

    public mutating func seek(toByteOffset offset: Int64) throws {
        guard offset >= 0, offset <= Int64(Int.max) else {
            throw FLACError.seekOutOfRange
        }
        position = Int(offset)
    }
}
