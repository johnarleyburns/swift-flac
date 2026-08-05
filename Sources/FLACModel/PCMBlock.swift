// SPDX-License-Identifier: LGPL-3.0-or-later

/// A block of interchannel PCM in planar (per-channel) `Int32` storage.
///
/// Samples are sign-valid in `[−(2^(bitDepth−1)), 2^(bitDepth−1) − 1]`. The
/// planar layout matches how subframes are coded (one channel at a time),
/// avoiding interleave churn in the hot path; callers holding interleaved
/// buffers convert at the boundary.
public struct PCMBlock: Sendable {
    /// The format of the carried samples.
    public var format: FLACStreamFormat
    /// One array per channel; all arrays MUST have equal length.
    public var channels: [[Int32]]

    /// The number of interchannel samples (frames) in the block.
    public var frameCount: Int { channels.first?.count ?? 0 }

    public init(format: FLACStreamFormat, channels: [[Int32]]) {
        precondition(
            channels.count == format.channelCount,
            "channels.count must equal format.channelCount"
        )
        precondition(
            channels.allSatisfy { $0.count == channels.first?.count },
            "all channel arrays must have equal length"
        )
        self.format = format
        self.channels = channels
    }
}
