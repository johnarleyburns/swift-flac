// SPDX-License-Identifier: LGPL-3.0-or-later

/// How the frame's channels are carried (RFC 9639 Table 16).
public enum ChannelAssignment: Sendable, Equatable {
    /// 1 channel, no decorrelation.
    case mono
    /// 2–8 channels, each subframe an independent channel.
    case independent(channelCount: Int)
    /// 2 channels: subframe 0 = left, subframe 1 = side (left − right).
    case leftSide
    /// 2 channels: subframe 0 = side (left − right), subframe 1 = right.
    case sideRight
    /// 2 channels: subframe 0 = mid, subframe 1 = side (left − right).
    case midSide

    /// The number of channels the frame carries.
    public var channelCount: Int {
        switch self {
        case .mono: return 1
        case .independent(let count): return count
        case .leftSide, .sideRight, .midSide: return 2
        }
    }

    /// The index of the side channel, if this assignment carries one.
    public var sideChannelIndex: Int? {
        switch self {
        case .leftSide, .midSide: return 1
        case .sideRight: return 0
        case .mono, .independent: return nil
        }
    }
}
