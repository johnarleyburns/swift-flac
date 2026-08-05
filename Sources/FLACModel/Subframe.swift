// SPDX-License-Identifier: LGPL-3.0-or-later

/// A decoded subframe (RFC 9639 §9.2) in parsed form.
///
/// Samples are stored `Int64` because a side channel carries `bitDepth + 1`
/// bits (up to 33 for 32-bit input). Residuals are `Int32` per the format's
/// range guarantee (|r| < 2³¹, §15.3). Wasted-bit counts are recorded but
/// already applied on the decode path; this model is for inspection and tests.
public enum Subframe: Sendable, Equatable {
    /// A single sample replicated across the block.
    case constant(Int64, wastedBits: Int)
    /// Unencoded samples.
    case verbatim([Int64], wastedBits: Int)
    /// Fixed predictor of the given order: warm-up samples plus coded
    /// residuals.
    case fixed(order: Int, warmup: [Int64], residual: [Int32], wastedBits: Int)
    /// Linear predictor: warm-up samples, coefficient precision (1–15),
    /// prediction shift (0–15), coefficients, coded residuals.
    case lpc(order: Int, warmup: [Int64], precision: Int, shift: Int, coeffs: [Int32], residual: [Int32], wastedBits: Int)

    /// The number of wasted bits the subframe declared (0 when none). The
    /// decoder shifts reconstructed samples left by this count before channel
    /// decorrelation reversal.
    public var wastedBits: Int {
        switch self {
        case .constant(_, let wasted): return wasted
        case .verbatim(_, let wasted): return wasted
        case .fixed(_, _, _, let wasted): return wasted
        case .lpc(_, _, _, _, _, _, let wasted): return wasted
        }
    }

    /// Materializes the decoded samples for a block of `blockSize` samples,
    /// applying the subframe's predictor to the coded residual. Wasted bits
    /// are NOT applied here (the caller shifts by `wastedBits` after
    /// reconstruction, per RFC 9639 §9.2.2).
    ///
    /// Samples are `Int64` because a side channel carries `bitDepth + 1`
    /// bits (up to 33 for 32-bit input); predictions accumulate in `Int64`
    /// per spec Appendix A.
    public func samples(blockSize: Int) -> [Int64] {
        switch self {
        case .constant(let value, _):
            return [Int64](repeating: value, count: blockSize)
        case .verbatim(let samples, _):
            return samples
        case .fixed(let order, let warmup, let residual, _):
            return Self.reconstructed(warmup: warmup, residual: residual, order: order, coeffs: nil, shift: 0)
        case .lpc(let order, let warmup, _, let shift, let coeffs, let residual, _):
            return Self.reconstructed(warmup: warmup, residual: residual, order: order, coeffs: coeffs, shift: shift)
        }
    }

    /// Reconstructs a subblock from warm-up samples and residuals using the
    /// fixed predictor of `order` (when `coeffs` is nil) or the linear
    /// predictor given by `coeffs` and `shift` (RFC 9639 §9.2.5–§9.2.6).
    ///
    /// Coefficients multiply the most recent past sample first (reverse
    /// chronological order). Predictions accumulate in `Int64`; per spec
    /// Appendix A this cannot overflow for any supported input.
    private static func reconstructed(
        warmup: [Int64],
        residual: [Int32],
        order: Int,
        coeffs: [Int32]?,
        shift: Int
    ) -> [Int64] {
        var samples = warmup
        samples.reserveCapacity(warmup.count + residual.count)
        for n in order..<(warmup.count + residual.count) {
            let prediction: Int64
            if let coeffs {
                var acc: Int64 = 0
                for j in 0..<order {
                    acc += Int64(coeffs[j]) * samples[n - 1 - j]
                }
                prediction = acc >> Int64(shift)
            } else {
                switch order {
                case 0: prediction = 0
                case 1: prediction = samples[n - 1]
                case 2: prediction = 2 * samples[n - 1] - samples[n - 2]
                case 3: prediction = 3 * samples[n - 1] - 3 * samples[n - 2] + samples[n - 3]
                default:
                    prediction = 4 * samples[n - 1] - 6 * samples[n - 2] + 4 * samples[n - 3] - samples[n - 4]
                }
            }
            samples.append(Int64(residual[n - order]) + prediction)
        }
        return samples
    }
}
