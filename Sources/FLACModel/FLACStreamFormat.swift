// SPDX-License-Identifier: LGPL-3.0-or-later

/// Describes the PCM a stream carries: sample rate, channel count, and bit
/// depth.
public struct FLACStreamFormat: Sendable, Hashable {
    /// Sample rate in Hz; 0...1_048_575 (the `u(20)` STREAMINFO range).
    ///
    /// A rate of 0 denotes a non-audio stream (RFC 9639 §8.2): the decoder
    /// still yields the integer samples; the encoder refuses to author it
    /// (spec XV.1).
    public var sampleRate: Int
    /// Channel count; 1...8.
    public var channelCount: Int
    /// Bit depth; 4...32.
    public var bitDepth: Int

    public init(sampleRate: Int, channelCount: Int, bitDepth: Int) {
        precondition(
            (0...1_048_575).contains(sampleRate),
            "sampleRate must be in 0...1_048_575"
        )
        precondition((1...8).contains(channelCount), "channelCount must be in 1...8")
        precondition((4...32).contains(bitDepth), "bitDepth must be in 4...32")
        self.sampleRate = sampleRate
        self.channelCount = channelCount
        self.bitDepth = bitDepth
    }
}
