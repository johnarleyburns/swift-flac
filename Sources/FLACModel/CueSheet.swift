// SPDX-License-Identifier: LGPL-3.0-or-later

/// A CUESHEET metadata block (RFC 9639 §8.7). Read-only in v1: the package
/// parses and exposes the structure but does not author it.
public struct CueSheet: Sendable, Equatable {
    /// The media catalog number: ASCII 0x20–0x7E, right-padded with zeros.
    public var catalogNumber: String
    /// Lead-in samples for CD-DA; 0 otherwise.
    public var leadInSamples: UInt64
    /// Whether the media is CD-DA.
    public var isCDDA: Bool
    /// The tracks, in order. The lead-out track (number 170 for CD-DA)
    /// terminates the list.
    public var tracks: [Track]

    /// One cuesheet track.
    public struct Track: Sendable, Equatable {
        /// Track offset in samples.
        public var offset: UInt64
        /// Track number.
        public var number: Int
        /// The 12-character ISRC.
        public var isrc: String
        /// Whether the track is audio (false = non-audio data track).
        public var isAudio: Bool
        /// Whether the track has pre-emphasis.
        public var preEmphasis: Bool
        /// The index points within the track.
        public var indexPoints: [IndexPoint]

        /// One index point within a track.
        public struct IndexPoint: Sendable, Equatable {
            /// Index point offset in samples.
            public var offset: UInt64
            /// Index point number.
            public var number: Int

            public init(offset: UInt64, number: Int) {
                self.offset = offset
                self.number = number
            }
        }

        public init(
            offset: UInt64,
            number: Int,
            isrc: String,
            isAudio: Bool,
            preEmphasis: Bool,
            indexPoints: [IndexPoint]
        ) {
            self.offset = offset
            self.number = number
            self.isrc = isrc
            self.isAudio = isAudio
            self.preEmphasis = preEmphasis
            self.indexPoints = indexPoints
        }
    }

    public init(catalogNumber: String, leadInSamples: UInt64, isCDDA: Bool, tracks: [Track]) {
        self.catalogNumber = catalogNumber
        self.leadInSamples = leadInSamples
        self.isCDDA = isCDDA
        self.tracks = tracks
    }
}
