// SPDX-License-Identifier: LGPL-3.0-or-later
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// Apodization windows for the LPC analysis pass (spec §34.1).
///
/// The window shapes the autocorrelation estimate before Levinson-Durbin;
/// the window is applied only to the analysis copy — warm-up samples and
/// residuals are always computed on the original integer samples. A preset
/// evaluates a *set* of windows per subframe and keeps the cheapest coded
/// result (spec §39), which is how `SwiftFlac` reaches ratio parity with the
/// reference `flac -8` without reproducing its internal window bookkeeping
/// (spec §IX.3).
public enum Apodization: Sendable, Equatable {
    /// No taper: the raw signal.
    case rectangular
    /// Tukey window with taper parameter `p` in [0, 1] (libFLAC's default is
    /// tukey(0.5)).
    case tukey(Double)
    /// Full Hann (cosine) window.
    case hann
    /// Welch (parabolic) window.
    case welch
    /// A `subdivide_tukey`-style window: `parts` subranges, each with a
    /// half-cosine taper at its boundaries, multiplied together. This is the
    /// preset's approximation of the reference's `subdivide_tukey(n)`
    /// (which evaluates partial/punchout subranges); acceptance is the
    /// ratio gate (CR-8), not reproduction of the reference's internals.
    case subdivideTukey(parts: Int)

    /// Applies the window to `x`, producing the analysis copy. All windows
    /// are normalized to 1.0 at their peaks; the caller is responsible for
    /// handling `n < 2` (the returned window is then all ones).
    static func apply(_ x: [Int32], _ window: Apodization) -> [Double] {
        let n = x.count
        var out = [Double](repeating: 1, count: n)
        if n < 2 {
            for i in 0..<n { out[i] = Double(x[i]) }
            return out
        }
        switch window {
        case .rectangular:
            for i in 0..<n { out[i] = Double(x[i]) }

        case .tukey(let p):
            // Spec §34.1: taper covers p·(n−1)/2 samples at each end. A zero
            // taper (p = 0) degenerates to the rectangular window.
            let taper = Int((p * Double(n - 1)) / 2.0)
            if taper <= 0 {
                for i in 0..<n { out[i] = Double(x[i]) }
            } else {
                for i in 0..<n {
                    let m: Double
                    if i < taper {
                        m = 0.5 * (1 + cos(Double.pi * (Double(i) / Double(taper) - 1)))
                    } else if i >= n - taper {
                        m = 0.5 * (1 + cos(Double.pi * (Double(i - (n - 1 - taper)) / Double(taper))))
                    } else {
                        m = 1.0
                    }
                    out[i] = Double(x[i]) * m
                }
            }

        case .hann:
            for i in 0..<n {
                out[i] = Double(x[i]) * 0.5 * (1 - cos(2 * .pi * Double(i) / Double(n - 1)))
            }

        case .welch:
            let c = Double(n - 1) / 2
            for i in 0..<n {
                let t = (Double(i) - c) / c
                out[i] = Double(x[i]) * (1 - t * t)
            }

        case .subdivideTukey(let parts):
            // The reference's window: `parts` subranges, each with a
            // half-cosine taper of `n/(parts+1)` samples at its boundaries,
            // multiplied together. Falls back to rectangular when the taper
            // degenerates (tiny blocks).
            guard parts > 1 else {
                for i in 0..<n { out[i] = Double(x[i]) }
                return out
            }
            let taper = (n / (parts + 1)) & ~1
            guard taper > 1 else {
                for i in 0..<n { out[i] = Double(x[i]) }
                return out
            }
            var w = [Double](repeating: 1, count: n)
            for j in 0..<parts {
                let t = (n / parts) * (j + 1)
                let limit = min(t, n)
                for i in 0..<limit {
                    if i < taper {
                        w[i] *= 0.5 - 0.5 * cos(Double.pi * Double(i) / Double(taper - 1))
                    } else if i >= t - taper {
                        w[i] *= 0.5 + 0.5 * cos(Double.pi * Double(i - t) / Double(taper - 1))
                    }
                }
            }
            for i in 0..<n { out[i] = Double(x[i]) * w[i] }
        }
        return out
    }
}
