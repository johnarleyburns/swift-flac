// SPDX-License-Identifier: LGPL-3.0-or-later

/// The STREAMINFO metadata block body (RFC 9639 §8.2), 34 bytes on the wire.
public struct StreamInfo: Sendable, Equatable {
    /// Minimum block size in samples used in the stream (excludes the last
    /// block). MUST be ≥ 16 in a conformant stream.
    public var minBlockSize: Int
    /// Maximum block size in samples; ≤ 65535 and ≥ min.
    public var maxBlockSize: Int
    /// Minimum frame size in bytes; 0 = unknown.
    public var minFrameSize: Int
    /// Maximum frame size in bytes; 0 = unknown.
    public var maxFrameSize: Int
    /// Sample rate in Hz; non-zero for audio (0 allowed for non-audio).
    public var sampleRate: Int
    /// Channel count; 1...8.
    public var channelCount: Int
    /// Bits per sample; 4...32.
    public var bitDepth: Int
    /// Total interchannel samples; 0 = unknown.
    public var totalSamples: Int64
    /// MD5 of the unencoded interleaved audio (16 bytes); all-zero = unknown.
    public var md5: [UInt8]

    public init(
        minBlockSize: Int,
        maxBlockSize: Int,
        minFrameSize: Int,
        maxFrameSize: Int,
        sampleRate: Int,
        channelCount: Int,
        bitDepth: Int,
        totalSamples: Int64,
        md5: [UInt8]
    ) {
        self.minBlockSize = minBlockSize
        self.maxBlockSize = maxBlockSize
        self.minFrameSize = minFrameSize
        self.maxFrameSize = maxFrameSize
        self.sampleRate = sampleRate
        self.channelCount = channelCount
        self.bitDepth = bitDepth
        self.totalSamples = totalSamples
        self.md5 = md5
    }
}
