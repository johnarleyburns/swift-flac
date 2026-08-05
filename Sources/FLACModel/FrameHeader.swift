// SPDX-License-Identifier: LGPL-3.0-or-later

/// A parsed frame header (RFC 9639 §9.1) with all codes resolved to concrete
/// values.
public struct FrameHeader: Sendable, Equatable {
    /// Whether the stream uses a fixed block size (frame numbers in the coded
    /// number field) or a variable block size (first-sample numbers).
    public enum BlockingStrategy: Sendable, Equatable {
        case fixed
        case variable
    }

    public var blockingStrategy: BlockingStrategy
    /// The block size in samples of this frame.
    public var blockSize: Int
    /// The sample rate in Hz, resolved (rate code `0b0000` defers to
    /// STREAMINFO; the decoder substitutes it before this value is produced).
    public var sampleRate: Int
    /// The channel assignment.
    public var channelAssignment: ChannelAssignment
    /// The bit depth of the carried samples.
    public var bitDepth: Int
    /// The coded number: the frame number (fixed) or first-sample number
    /// (variable).
    public var codedNumber: UInt64

    /// The number of the channel whose subframe carries side data (+1 bit
    /// depth), if any.
    public var sideChannelIndex: Int? { channelAssignment.sideChannelIndex }

    public init(
        blockingStrategy: BlockingStrategy,
        blockSize: Int,
        sampleRate: Int,
        channelAssignment: ChannelAssignment,
        bitDepth: Int,
        codedNumber: UInt64
    ) {
        self.blockingStrategy = blockingStrategy
        self.blockSize = blockSize
        self.sampleRate = sampleRate
        self.channelAssignment = channelAssignment
        self.bitDepth = bitDepth
        self.codedNumber = codedNumber
    }
}
