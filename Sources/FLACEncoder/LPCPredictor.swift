// SPDX-License-Identifier: LGPL-3.0-or-later
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import FLACPrimitives

/// The linear-prediction pipeline (spec §34): window → autocorrelate →
/// Levinson-Durbin → noise-shaped quantize → form residual. The encoder runs
/// it once per apodization window and per order it evaluates, and the caller
/// (SubframeEncoder) costs the survivors with the Rice optimizer (§35),
/// keeping the global best across CONSTANT / FIXED / LPC / VERBATIM.
///
/// Everything here is deterministic: the same subblock, options, and bit
/// depth always produce the same candidates (spec NFR-3).
enum LPCPredictor {
    /// A fully assembled LPC candidate ready for Rice costing: quantized
    /// coefficients, shift, and the residual (length `blockSize − order`)
    /// formed against the *unwindowed* integer samples.
    struct Candidate: Sendable {
        var order: Int
        var precision: Int
        var shift: Int
        var coeffs: [Int32]
        var residual: [Int32]
    }

    // MARK: - Autocorrelation (spec §34.2)

    /// `r[lag] = Σ_{i≥lag} wx[i]·wx[i−lag]` for lags `0...maxLag`.
    /// `r[0]` is the windowed signal energy; when it is zero the block is
    /// silent and LPC is skipped (CONSTANT/FIXED handle it).
    ///
    /// This runs once per (subframe, window) — the encoder's hot path — so it
    /// iterates with raw pointers to dodge per-element bounds checks in debug
    /// builds.
    static func autocorrelation(_ wx: [Double], maxLag: Int) -> [Double] {
        var r = [Double](repeating: 0, count: maxLag + 1)
        wx.withUnsafeBufferPointer { buffer in
            guard let base = buffer.baseAddress else { return }
            let n = buffer.count
            for lag in 0...maxLag {
                var acc = 0.0
                var p = base + lag
                var q = base
                for _ in lag..<n {
                    acc += p.pointee * q.pointee
                    p += 1
                    q += 1
                }
                r[lag] = acc
            }
        }
        return r
    }

    // MARK: - Levinson-Durbin (spec §34.3)

    struct LevinsonResult {
        /// Predictor coefficients per order; `coeffsByOrder[o].count == o`.
        /// FLAC coefficients predict `x(n)` from past samples in reverse
        /// chronological order (`lpc[j]` multiplies `x(n−1−j)`).
        var coeffsByOrder: [[Double]]
        /// Prediction error (residual energy) per order, from the recursion.
        var errorByOrder: [Double]
    }

    /// Solves the Yule-Walker equations for every order `1...maxOrder` in one
    /// pass. The AR reflection recursion uses `a[1...i]`; the FLAC predictor
    /// coefficients are the negation `lpc[j] = −a[j+1]` (spec §34.3).
    static func levinson(_ r: [Double], maxOrder: Int) -> LevinsonResult {
        var err = r[0]
        var a = [Double](repeating: 0, count: maxOrder + 1)
        var coeffsByOrder = [[Double]](repeating: [], count: maxOrder + 1)
        var errorByOrder = [Double](repeating: 0, count: maxOrder + 1)
        for i in 1...maxOrder {
            var acc = r[i]
            for j in 1..<i { acc += a[j] * r[i - j] }
            let k = err > 0 ? -acc / err : 0.0
            var newA = a
            newA[i] = k
            for j in 1..<i { newA[j] = a[j] + k * a[i - j] }
            a = newA
            err *= (1 - k * k)
            errorByOrder[i] = err
            coeffsByOrder[i] = (0..<i).map { -a[$0 + 1] }
        }
        return LevinsonResult(coeffsByOrder: coeffsByOrder, errorByOrder: errorByOrder)
    }

    // MARK: - Noise-shaped quantization (spec §34.4)

    struct QuantizedLPC: Sendable {
        var coeffs: [Int32]
        var shift: Int
        var precision: Int
    }

    /// Quantizes `lpc` to `precision`-bit integers with a shared right shift
    /// and error-feedback rounding (noise shaping). Returns nil when the
    /// coefficients cannot be represented without a negative shift — the
    /// caller then falls back to a lower order or precision.
    static func quantize(_ lpc: [Double], precision: Int) -> QuantizedLPC? {
        precondition(precision >= 1 && precision <= 15)
        var cmax = 0.0
        for c in lpc { cmax = max(cmax, abs(c)) }
        guard cmax > 0 else { return nil }

        // Shift derivation (spec §34.4): with `e` the frexp exponent of cmax
        // (i.e. floor(log2(cmax)) = e − 1), the reference computes
        // shift = precision − 1 − (e − 1) − 1 = precision − e − 1.
        // (Verified: `flac -8` on a 440 Hz tone yields precision 12, shift 10,
        // coeffs [2044, −1024] — exactly precision − e − 1 = 12 − 1 − 1.)
        let e = Int(cmax.exponent) + 1
        var shift = precision - e - 1
        if shift > 15 { shift = 15 }
        guard shift >= 0 else { return nil }

        let qmax = Int32((1 << (precision - 1)) - 1)
        let qmin = Int32(-(1 << (precision - 1)))
        let scale = Double(sign: .plus, exponent: shift, significand: 1)
        var error = 0.0
        var q = [Int32](repeating: 0, count: lpc.count)
        for i in 0..<lpc.count {
            error += lpc[i] * scale
            var v = error.rounded() // half away from zero, like the reference
            if v > Double(qmax) { v = Double(qmax) }
            if v < Double(qmin) { v = Double(qmin) }
            let qi = Int32(v)
            error -= Double(qi) // carry the rounding error forward
            q[i] = qi
        }
        return QuantizedLPC(coeffs: q, shift: shift, precision: precision)
    }

    // MARK: - Residual formation (spec §34.6)

    /// Forms the residual `x[n] − (Σ_j coeffs[j]·x[n−1−j]) >> shift` for
    /// `n = order..<x.count`. Returns nil if any residual violates the
    /// format's range guard |r| < 2³¹ (§15.3); the caller then disqualifies
    /// this predictor. The `Int64` accumulator cannot overflow for the
    /// supported depths and orders (spec Appendix A).
    ///
    /// This runs once per LPC candidate — the encoder's hot path — so the
    /// inner accumulation iterates with raw pointers to dodge per-element
    /// bounds checks in debug builds.
    static func residual(_ x: [Int32], q: QuantizedLPC) -> [Int32]? {
        let order = q.coeffs.count
        guard order < x.count else { return nil }
        var res = [Int32](repeating: 0, count: x.count - order)
        let bound = Int64(1) << 31
        var violated = false
        q.coeffs.withUnsafeBufferPointer { coeffs in
            x.withUnsafeBufferPointer { xb in
                guard let base = xb.baseAddress, let cb = coeffs.baseAddress else { return }
                res.withUnsafeMutableBufferPointer { rb in
                    guard let rbase = rb.baseAddress else { return }
                    let shift = Int64(q.shift)
                    for n in order..<xb.count {
                        var acc: Int64 = 0
                        var cp = cb
                        var xp = base + (n - 1)
                        for _ in 0..<order {
                            acc += Int64(cp.pointee) * Int64(xp.pointee)
                            cp += 1
                            xp -= 1
                        }
                        let prediction = acc >> shift
                        let r = Int64(base[n]) - prediction
                        if r >= bound || r <= -bound {
                            violated = true
                            return
                        }
                        rbase[n - order] = Int32(r)
                    }
                }
            }
        }
        return violated ? nil : res
    }

    // MARK: - Order & precision selection (spec §34.5)

    /// The adaptive coefficient precision: `clamp(2 + depth/2 +
    /// floor(log2(blockSize))/2, 5, 15)` (spec §34.4, Appendix D).
    static func adaptivePrecision(depth: Int, blockSize: Int) -> Int {
        let raw = 2 + depth / 2 + (Int.bitWidth - blockSize.leadingZeroBitCount - 1) / 2
        return min(15, max(5, raw))
    }

    /// The estimated coded bits of an order-o subframe (spec §34.5):
    /// warm-ups, the precision and shift fields, the coefficients, and the
    /// residual entropy estimate from the prediction error.
    static func estimatedBits(
        order: Int, depth: Int, precision: Int, blockSize: Int, error: Double
    ) -> Double {
        let perSample = error > 0 ? max(0, 0.5 * log2(error / Double(blockSize))) : 0.0
        return Double(order) * Double(depth) + 4 + 5 + Double(order * precision)
            + Double(blockSize) * perSample
    }

    // MARK: - Candidate search

    /// The precisions tried per order when exhaustive precision search is on:
    /// the full representable range is bounded below by the adaptive value
    /// minus two, so low-depth blocks still get a real search while the
    /// typical CD case tries a few values around the adaptive optimum.
    static func precisionSearchSet(adaptive: Int) -> [Int] {
        let low = max(5, adaptive - 2)
        return stride(from: 15, through: low, by: -1).map { $0 }
    }

    /// Builds the LPC candidates for `samples` (wasted bits already shifted
    /// out, at `depth` bits per sample) for one apodization window.
    private static func candidatesForWindow(
        _ window: Apodization,
        samples: [Int32],
        depth: Int,
        blockSize: Int,
        maxOrder: Int,
        precisions: [Int]
    ) -> [Candidate] {
        let orderCap = min(maxOrder, blockSize - 1)
        guard orderCap >= 1 else { return [] }

        let wx = Apodization.apply(samples, window)
        let r = autocorrelation(wx, maxLag: orderCap)
        guard r[0] > 0 else { return [] } // silent block → CONSTANT/FIXED

        let lev = levinson(r, maxOrder: orderCap)
        var out: [Candidate] = []
        for order in 1...orderCap {
            for precision in precisions {
                guard let q = quantize(lev.coeffsByOrder[order], precision: precision),
                      let res = residual(samples, q: q) else {
                    continue
                }
                out.append(Candidate(
                    order: order, precision: precision, shift: q.shift,
                    coeffs: q.coeffs, residual: res
                ))
            }
        }
        return out
    }

    /// Returns the LPC candidates the caller should Rice-cost exactly.
    ///
    /// - `exhaustiveModelSearch` (`.maximum`, akin to `flac -e`): every order
    ///   and every precision in the search set, across all windows.
    /// - Otherwise: rank (window, order) pairs by the §34.5 estimate and
    ///   return only the top `exactOrderCount` pairs, at the single chosen
    ///   precision — the estimate then exhaustive approach of `.high`, and
    ///   estimate-only of `.fast`/`.default`.
    static func candidates(
        samples: [Int32],
        depth: Int,
        blockSize: Int,
        maxOrder: Int,
        windows: [Apodization],
        qlpCoeffPrecision: Int?,
        exhaustivePrecisionSearch: Bool,
        exhaustiveModelSearch: Bool,
        exactOrderCount: Int
    ) -> [Candidate] {
        let orderCap = min(maxOrder, blockSize - 1)
        guard orderCap >= 1, !windows.isEmpty else {
            return []
        }

        let adaptive = adaptivePrecision(depth: depth, blockSize: blockSize)
        let precisions: [Int]
        if let fixed = qlpCoeffPrecision {
            precisions = [fixed]
        } else if exhaustivePrecisionSearch {
            precisions = precisionSearchSet(adaptive: adaptive)
        } else {
            precisions = [adaptive]
        }

        if exhaustiveModelSearch {
            var out: [Candidate] = []
            for window in windows {
                out.append(contentsOf: candidatesForWindow(
                    window, samples: samples, depth: depth, blockSize: blockSize,
                    maxOrder: orderCap, precisions: precisions
                ))
            }
            return out
        }

        // Estimate pass: rank (window, order) pairs by §34.5 estimated bits.
        var ranked: [(bits: Double, window: Apodization, order: Int)] = []
        for window in windows {
            let wx = Apodization.apply(samples, window)
            let r = autocorrelation(wx, maxLag: orderCap)
            guard r[0] > 0 else { continue }
            let lev = levinson(r, maxOrder: orderCap)
            for order in 1...orderCap {
                let bits = estimatedBits(
                    order: order, depth: depth, precision: precisions[0],
                    blockSize: blockSize, error: lev.errorByOrder[order]
                )
                ranked.append((bits, window, order))
            }
        }
        ranked.sort { $0.bits < $1.bits }

        var out: [Candidate] = []
        for entry in ranked.prefix(max(1, exactOrderCount)) {
            let wx = Apodization.apply(samples, entry.window)
            let r = autocorrelation(wx, maxLag: orderCap)
            guard r[0] > 0 else { continue }
            let lev = levinson(r, maxOrder: orderCap)
            for precision in precisions {
                guard let q = quantize(lev.coeffsByOrder[entry.order], precision: precision),
                      let res = residual(samples, q: q) else {
                    continue
                }
                out.append(Candidate(
                    order: entry.order, precision: precision, shift: q.shift,
                    coeffs: q.coeffs, residual: res
                ))
            }
        }
        return out
    }
}
