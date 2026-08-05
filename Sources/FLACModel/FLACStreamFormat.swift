// SPDX-License-Identifier: LGPL-3.0-or-later

/// Describes the PCM a stream carries: sample rate, channel count, and bit
/// depth.
public struct FLACStreamFormat: Sendable, Hashable {
    /// Sample rate in Hz; 1...1_048_575 (the `u(20)` STREAMINFO range).
    public var sampleRate: Int
    /// Channel count; 1...8.
    public var channelCount: Int
    /// Bit depth; 4...32.
    public var bitDepth: Int

    public init(sampleRate: Int, channelCount: Int, bitDepth: Int) {
        precondition(
            (1...1_048_575).contains(sampleRate),
            "sampleRate must be in 1...1_048_575"
        )
        precondition((1...8).contains(channelCount), "channelCount must be in 1...8")
        precondition((4...32).contains(bitDepth), "bitDepth must be in 4...32")
        self.sampleRate = sampleRate
        self.channelCount = channelCount
        self.bitDepth = bitDepth
    }
}
