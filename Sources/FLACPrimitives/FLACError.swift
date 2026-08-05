// SPDX-License-Identifier: LGPL-3.0-or-later

/// The typed error surface of the codec. Every `throw` in the package uses one
/// of these cases; there is no `fatalError` on data-dependent paths.
///
/// The decoder distinguishes *forbidden* patterns (hard rejects, per RFC 9639
/// Table 1) from *reserved* values (surfaced as typed `reservedValue` errors).
public enum FLACError: Error, Sendable, Equatable {
    /// The byte source did not begin with the `fLaC` signature.
    case notFLAC
    /// The stream ended in the middle of a structure. `expected` is in bits.
    case truncated(expected: Int, got: Int)
    /// A pattern that RFC 9639 forbids absolutely (metadata type 127, block
    /// size 65536, precision code `0b1111`, negative predictor shift, ...).
    case forbiddenPattern(String)
    /// A field set to a value reserved by the format (e.g. channel code `0b1011`).
    case reservedValue(field: String, value: Int)
    /// A frame-header CRC-8 or frame-footer CRC-16 mismatch.
    case crcMismatch(kind: CRCKind)
    /// The decoded audio's MD5 does not match the STREAMINFO MD5.
    case md5Mismatch
    /// A feature outside the supported scope, or a request the codec declines.
    case unsupported(String)
    case invalidStreamInfo(String)
    case invalidFrameHeader(String)
    case invalidSubframe(String)
    /// A residual exceeded the format's range, or a decoded sample exceeded
    /// the declared bit depth.
    case residualOutOfRange
    /// Encoder: a sample value falls outside the declared bit depth.
    case inputOutOfRange(String)
    /// A seek target fell outside the stream.
    case seekOutOfRange
    /// The underlying byte source/sink reported a failure.
    case ioFailure(underlying: String)

    /// Which CRC failed to verify.
    public enum CRCKind: Sendable, Equatable {
        /// The 8-bit frame-header CRC (polynomial `0x07`).
        case header8
        /// The 16-bit frame-footer CRC (polynomial `0x8005`).
        case footer16
    }
}
