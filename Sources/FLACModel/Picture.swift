// SPDX-License-Identifier: LGPL-3.0-or-later

/// A PICTURE metadata block (RFC 9639 §8.8), from the ID3v2 APIC lineage.
public struct Picture: Sendable, Equatable {
    /// The 32-bit picture type (see `PictureKind`); values 0...20 are
    /// defined, anything else is preserved opaquely.
    public var type: Int
    /// The media type (e.g. `image/jpeg`); the literal `-->` means `data`
    /// holds a URI.
    public var mediaType: String
    /// A UTF-8 description.
    public var description: String
    /// Width in pixels (informational).
    public var width: Int
    /// Height in pixels (informational).
    public var height: Int
    /// Bits per pixel (informational).
    public var colorDepth: Int
    /// Colors used, for indexed images; 0 otherwise (informational).
    public var colorsUsed: Int
    /// The image bytes, or a URI when `mediaType == "-->"`.
    public var data: [UInt8]

    /// The picture type expressed as a defined `PictureKind`, if it is one.
    public var kind: PictureKind? { PictureKind(rawValue: type) }

    public init(
        type: Int,
        mediaType: String,
        description: String,
        width: Int,
        height: Int,
        colorDepth: Int,
        colorsUsed: Int,
        data: [UInt8]
    ) {
        self.type = type
        self.mediaType = mediaType
        self.description = description
        self.width = width
        self.height = height
        self.colorDepth = colorDepth
        self.colorsUsed = colorsUsed
        self.data = data
    }
}

/// The defined PICTURE types (Table 13). Type 3 (front cover) is the common
/// authoring choice.
public enum PictureKind: Int, Sendable, CaseIterable {
    case other = 0
    case fileIcon32x32 = 1
    case otherFileIcon = 2
    case frontCover = 3
    case backCover = 4
    case leafletPage = 5
    case media = 6
    case leadArtist = 7
    case artist = 8
    case conductor = 9
    case bandOrchestra = 10
    case composer = 11
    case lyricist = 12
    case recordingLocation = 13
    case duringRecording = 14
    case duringPerformance = 15
    case screenCapture = 16
    case brightColoredFish = 17
    case illustration = 18
    case bandLogo = 19
    case publisherLogo = 20
}
