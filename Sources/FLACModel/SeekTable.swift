// SPDX-License-Identifier: LGPL-3.0-or-later

/// One 18-byte seek point (RFC 9639 §8.5).
public struct SeekPoint: Sendable, Equatable {
    /// First sample of the target frame, or `0xFFFF_FFFF_FFFF_FFFF` for a
    /// placeholder.
    public var sampleNumber: UInt64
    /// Offset from the first byte of the first frame header to the first byte
    /// of the target frame's header.
    public var byteOffset: UInt64
    /// Number of samples in the target frame.
    public var frameSamples: UInt16

    /// Whether this point is a placeholder (used to fill a reserved table).
    public var isPlaceholder: Bool {
        sampleNumber == 0xFFFF_FFFF_FFFF_FFFF
    }

    /// A placeholder point: reserved table slots that do not name a real
    /// seek target. Placeholders MUST appear only at the end of a table.
    public static var placeholder: SeekPoint {
        SeekPoint(
            sampleNumber: 0xFFFF_FFFF_FFFF_FFFF,
            byteOffset: 0xFFFF_FFFF_FFFF_FFFF,
            frameSamples: 0xFFFF
        )
    }

    public init(sampleNumber: UInt64, byteOffset: UInt64, frameSamples: UInt16) {
        self.sampleNumber = sampleNumber
        self.byteOffset = byteOffset
        self.frameSamples = frameSamples
    }
}

/// A SEEKTABLE metadata block body: zero or more seek points; point count =
/// body length / 18.
public struct SeekTable: Sendable, Equatable {
    /// The seek points. Real points are ascending and unique by sample number;
    /// any placeholders come last.
    public var points: [SeekPoint]

    public init(points: [SeekPoint] = []) {
        self.points = points
    }
}
