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
}
