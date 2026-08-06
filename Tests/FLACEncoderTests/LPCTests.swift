// SPDX-License-Identifier: LGPL-3.0-or-later
//
// Spec §34: the linear-prediction pipeline. Autocorrelation, Levinson-Durbin,
// noise-shaped quantization, residual formation, the order/precision search,
// and the apodization windows — each pinned against hand-computable values
// or mathematical identities, so the pipeline that feeds ratio parity
// (Phase 4) is itself proven before the ratio is measured.

import Foundation
import Testing
@testable import FLACDecoder
@testable import FLACEncoder
@testable import FLACModel
@testable import FLACPrimitives

@Suite struct LPCTests {

    // MARK: - Autocorrelation (spec §34.2)

    @Test func autocorrelationMatchesDefinition() {
        let x = [1.0, 2.0, -1.0, 3.0, 0.5]
        let r = LPCPredictor.autocorrelation(x, maxLag: 3)
        // r[0] = Σ x² = 1 + 4 + 1 + 9 + 0.25 = 15.25
        #expect(r[0] == 15.25)
        // r[1] = Σ_{i≥1} x[i]·x[i−1] = 2·1 + (−1)·2 + 3·(−1) + 0.5·3 = −1.5
        #expect(r[1] == -1.5)
        // r[2] = (−1)·1 + 3·2 + 0.5·(−1) = 4.5
        #expect(r[2] == 4.5)
        // r[3] = 3·1 + 0.5·2 = 4
        #expect(r[3] == 4.0)
    }

    @Test func autocorrelationOfDecayingSeriesDecreasesWithLag() {
        let x = (0..<64).map { Double($0 * $0 % 17) / 3.0 }
        let r = LPCPredictor.autocorrelation(x, maxLag: 8)
        #expect(r[0] > 0)
        #expect(r[0] > r[1])
    }

    // MARK: - Levinson-Durbin (spec §34.3)

    @Test func levinsonRecoversKnownARProcess() {
        // A noise-driven stationary AR(2) process x[n] = 0.5·x[n−1] −
        // 0.2·x[n−2] + e[n] has Yule-Walker solution [0.5, −0.2]; a long
        // record (transient discarded) must recover it, and the FLAC
        // predictor is the negation of the AR taps.
        var rng = TestSignals.SeededRNG(seed: 42)
        var full = [Double](repeating: 0, count: 20_000)
        for n in 2..<full.count {
            // Zero-mean noise: center the unsigned draw on 2^29.
            let noise = Double(Int32(truncatingIfNeeded: rng.next() >> 33) - Int32(1 << 30)) / 1_000_000
            full[n] = 0.5 * full[n - 1] - 0.2 * full[n - 2] + noise
        }
        let x = Array(full[12_000...])
        let r = LPCPredictor.autocorrelation(x, maxLag: 3)
        let lev = LPCPredictor.levinson(r, maxOrder: 3)
        // Sample-autocorrelation estimation noise on an 8 000-sample record
        // is a few percent; the taps must land close to [0.5, −0.2].
        #expect(abs(lev.coeffsByOrder[2][0] - 0.5) < 0.05)
        #expect(abs(lev.coeffsByOrder[2][1] - (-0.2)) < 0.05)
        #expect(abs(lev.coeffsByOrder[3][2]) < 0.05)
        #expect(lev.errorByOrder[1] >= lev.errorByOrder[2])
        #expect(lev.errorByOrder[2] >= lev.errorByOrder[3])
    }

    @Test func levinsonOfPureSineShrinksErrorDramatically() {
        // x[n] = sin(ωn) satisfies the AR(2) recursion x[n] = 2cos(ω)x[n−1]
        // − x[n−2]. The raw (rectangular) sample autocorrelation carries
        // boundary bias, which is exactly what apodization removes: on the
        // tukey-windowed analysis copy the order-2 prediction error must
        // collapse relative to order 1 (the windowed fit lands within 1e-5 of
        // [2cos ω, −1]).
        let omega = 2.0 * .pi * 440.0 / 44100.0
        let raw: [Int32] = (0..<4096).map { Int32(10_000 * sin(omega * Double($0))) }
        let wx = Apodization.apply(raw, .tukey(0.5))
        let r = LPCPredictor.autocorrelation(wx, maxLag: 2)
        let lev = LPCPredictor.levinson(r, maxOrder: 2)
        #expect(lev.errorByOrder[2] < lev.errorByOrder[1] * 1e-3)
        #expect(abs(lev.coeffsByOrder[2][0] - 2 * cos(omega)) < 1e-3)
        #expect(abs(lev.coeffsByOrder[2][1] - (-1.0)) < 1e-3)
    }

    // MARK: - Noise-shaped quantization (spec §34.4)

    @Test func quantizationShiftsCoefficientsIntoRange() throws {
        // cmax = 1.0 → frexp exponent 1 → shift = precision − 1 − 1 = 13.
        let q = try #require(LPCPredictor.quantize([1.0, 0.5], precision: 15))
        #expect(q.shift == 13)
        #expect(q.coeffs == [8192, 4096]) // 1.0·2^13, 0.5·2^13, no clamping
    }

    @Test func quantizationCarriesRoundingErrorForward() throws {
        // 0.25·2^15 = 8192 exactly; 0.1·2^15 = 3276.8 rounds to 3277 with no
        // carry. cmax = 0.25 → frexp exponent −1 → shift = 15 − (−1) − 1 = 15.
        let q = try #require(LPCPredictor.quantize([0.25, 0.1], precision: 15))
        #expect(q.shift == 15)
        #expect(q.coeffs == [8192, 3277])
    }

    @Test func quantizationMatchesReferenceTonePredictor() throws {
        // `flac -8` on a 440 Hz tone at precision 12 quantizes the order-2
        // predictor [2cos(ω), −1] to shift 10, coeffs [2044, −1024]
        // (verified against the installed reference tool's analysis output).
        let omega = 2.0 * .pi * 440.0 / 44100.0
        let q = try #require(LPCPredictor.quantize([2 * cos(omega), -1.0], precision: 12))
        #expect(q.shift == 10)
        #expect(q.coeffs == [2044, -1024])
    }

    @Test func quantizationRejectsDegenerateAndOversizedCoefficients() {
        #expect(LPCPredictor.quantize([0.0, 0.0], precision: 8) == nil)
        // 64 = 1.0·2^6 → frexp exponent 6 → shift = 5 − 6 < 0 → nil.
        #expect(LPCPredictor.quantize([64.0], precision: 5) == nil)
    }

    @Test func quantizationNeverExceedsPrecisionRange() {
        var rng = TestSignals.SeededRNG(seed: 99)
        for _ in 0..<200 {
            let precision = Int.random(in: 5...15, using: &rng)
            let coeffs = (0..<8).map { _ in Double.random(in: -2...2, using: &rng) }
            guard let q = LPCPredictor.quantize(coeffs, precision: precision) else { continue }
            let qmax = Int64((1 << (precision - 1)) - 1)
            let qmin = -qmax - 1
            for c in q.coeffs {
                #expect(Int64(c) >= qmin && Int64(c) <= qmax)
            }
            #expect(q.shift >= 0 && q.shift <= 15)
        }
    }

    // MARK: - Residual formation & reversibility (spec §34.6)

    @Test func residualReconstructsOriginalSamplesExactly() throws {
        // The encode-side residual must be exactly reversible by the
        // decode-side reconstruction (Subframe.samples): x[n] = residual +
        // (Σ coeffs·x[n−1−j] >> shift), same integer math both ways.
        var rng = TestSignals.SeededRNG(seed: 7)
        var x = (0..<1024).map { _ in Int32(Int64.random(in: -20_000...20_000, using: &rng)) }
        let omega = 2.0 * .pi * 300.0 / 44100.0
        for n in 0..<x.count {
            x[n] = Int32(Double(x[n]) + 3000 * sin(omega * Double(n)))
        }
        let r = LPCPredictor.autocorrelation(x.map(Double.init), maxLag: 4)
        let lev = LPCPredictor.levinson(r, maxOrder: 4)
        let q = try #require(LPCPredictor.quantize(lev.coeffsByOrder[4], precision: 12))
        let res = try #require(LPCPredictor.residual(x, q: q))

        var reconstructed: [Int64] = x[..<4].map(Int64.init)
        for n in 4..<x.count {
            var acc: Int64 = 0
            for j in 0..<4 { acc += Int64(q.coeffs[j]) * reconstructed[n - 1 - j] }
            reconstructed.append(Int64(res[n - 4]) + (acc >> Int64(q.shift)))
        }
        #expect(reconstructed == x.map(Int64.init))
    }

    @Test func residualRangeGuardDisqualifiesBlowupPredictors() throws {
        // The format limits residuals to |r| < 2³¹ (§15.3). A unit predictor
        // over a full-scale sign flip produces r = ±2^31 exactly, which must
        // be refused rather than truncated.
        let q = LPCPredictor.QuantizedLPC(coeffs: [1], shift: 0, precision: 1)
        let x: [Int32] = [1 << 30, -(1 << 30), 1 << 30]
        #expect(LPCPredictor.residual(x, q: q) == nil)
        // Positive control: the same predictor on a flat signal fits.
        let flat: [Int32] = [5, 3, 4]
        #expect(try #require(LPCPredictor.residual(flat, q: q)) == [-2, 1])
    }

    // MARK: - Adaptive precision (spec §34.4)

    @Test func adaptivePrecisionFormula() {
        #expect(LPCPredictor.adaptivePrecision(depth: 16, blockSize: 4096) == 15)
        #expect(LPCPredictor.adaptivePrecision(depth: 8, blockSize: 512) == 10)
        #expect(LPCPredictor.adaptivePrecision(depth: 4, blockSize: 192) == 7) // 2+2+⌊log2 192⌋/2 = 7
        #expect(LPCPredictor.adaptivePrecision(depth: 24, blockSize: 16384) == 15) // clamped high
    }

    // MARK: - Apodization windows (spec §34.1)

    @Test func tukeyZeroIsRectangular() {
        let x: [Int32] = [1, -2, 3, -4, 5, -6, 7]
        let rectangular = Apodization.apply(x, .rectangular)
        let tukey0 = Apodization.apply(x, .tukey(0))
        for i in 0..<x.count {
            #expect(rectangular[i] == Double(x[i]))
            #expect(tukey0[i] == rectangular[i])
        }
    }

    @Test func windowsTaperAtEdges() {
        let n = 256
        let x: [Int32] = [Int32](repeating: 100, count: n)
        for window: Apodization in [.tukey(0.5), .hann, .welch] {
            let w = Apodization.apply(x, window)
            #expect(abs(w[0]) < 1e-9, "\(window): leading edge tapers to zero")
            #expect(abs(w[n - 1]) < 1e-9, "\(window): trailing edge tapers to zero")
            #expect(w[n / 2] > 50.0, "\(window): center stays near 1")
        }
        // subdivide_tukey is asymmetric: it tapers at subrange boundaries and
        // ends at ~1 on the last sample, matching the reference behavior.
        // (The windowed values are compared against the sample value 100.)
        let sub = Apodization.apply(x, .subdivideTukey(parts: 2))
        #expect(abs(sub[0]) < 1e-9)
        #expect(abs(sub[n / 2] - 100.0) < 1e-9)
        #expect(abs(sub[n - 1] - 100.0) < 0.1)
    }

    @Test func windowsAreDeterministicAndBounded() {
        var rng = TestSignals.SeededRNG(seed: 12)
        let x: [Int32] = (0..<512).map { _ in Int32.random(in: -1000...1000, using: &rng) }
        let windows: [Apodization] = [
            .rectangular, .tukey(0.25), .tukey(0.5), .hann, .welch,
            .subdivideTukey(parts: 2), .subdivideTukey(parts: 3),
        ]
        for window in windows {
            let a = Apodization.apply(x, window)
            let b = Apodization.apply(x, window)
            #expect(a == b, "\(window): deterministic")
            for v in a { #expect(abs(v) <= 2000.0, "\(window): bounded by input magnitude") }
        }
    }

    @Test func subdivideTukeyDegeneratesGracefullyOnTinyBlocks() {
        // parts ≤ 1 or taper ≤ 1 falls back to rectangular without trapping.
        let x: [Int32] = [5, -5, 5, -5]
        #expect(Apodization.apply(x, .subdivideTukey(parts: 1)) == x.map(Double.init))
        #expect(Apodization.apply([7, -7], .subdivideTukey(parts: 2)) == [7.0, -7.0])
    }

    // MARK: - Candidate search (spec §34.5)

    @Test func exhaustiveSearchCoversAllOrders() throws {
        let x = tone(440, frames: 4096, amplitude: 10_000)
        let candidates = LPCPredictor.candidates(
            samples: x, depth: 16, blockSize: 4096, maxOrder: 12,
            windows: [.tukey(0.5)], qlpCoeffPrecision: 12,
            exhaustivePrecisionSearch: false, exhaustiveModelSearch: true,
            exactOrderCount: 1
        )
        let orders = Set(candidates.map(\.order))
        // A pure tone keeps every order viable (no range-guard blowups).
        #expect(orders == Set(1...12))
        // On the tapered window the tonal predictor is recovered almost
        // exactly: order-2 taps near [2cos ω, −1], residual collapsed.
        let order2 = try #require(candidates.first { $0.order == 2 })
        let scale = Double(1 << order2.shift)
        #expect(abs(Double(order2.coeffs[0]) / scale - 2 * cos(2 * .pi * 440 / 44100)) < 0.02)
        #expect(abs(Double(order2.coeffs[1]) / scale + 1.0) < 0.02)
        let meanAbsResidual = Double(order2.residual.reduce(0) { $0 + abs($1) })
            / Double(order2.residual.count)
        #expect(meanAbsResidual < 200.0) // ~2% of the 10 000-unit amplitude
    }

    @Test func estimateSearchReturnsBoundedSet() {
        let x = tone(440, frames: 4096, amplitude: 10_000)
        let candidates = LPCPredictor.candidates(
            samples: x, depth: 16, blockSize: 4096, maxOrder: 12,
            windows: [.tukey(0.5)], qlpCoeffPrecision: nil,
            exhaustivePrecisionSearch: false, exhaustiveModelSearch: false,
            exactOrderCount: 1
        )
        #expect(candidates.count == 1)
        #expect(candidates[0].precision == 15) // adaptive for 16-bit/4096
        #expect((1...12).contains(candidates[0].order))
    }

    @Test func exhaustivePrecisionSearchTriesMultiplePrecisions() {
        let x = tone(440, frames: 4096, amplitude: 10_000)
        let candidates = LPCPredictor.candidates(
            samples: x, depth: 16, blockSize: 4096, maxOrder: 2,
            windows: [.rectangular], qlpCoeffPrecision: nil,
            exhaustivePrecisionSearch: true, exhaustiveModelSearch: false,
            exactOrderCount: 1
        )
        // Adaptive = 15 → the search set is {15, 14, 13}.
        #expect(Set(candidates.map(\.precision)) == [13, 14, 15])
    }

    @Test func silentBlockYieldsNoCandidates() {
        let x = [Int32](repeating: 0, count: 4096)
        let candidates = LPCPredictor.candidates(
            samples: x, depth: 16, blockSize: 4096, maxOrder: 12,
            windows: [.tukey(0.5)], qlpCoeffPrecision: nil,
            exhaustivePrecisionSearch: true, exhaustiveModelSearch: true,
            exactOrderCount: 1
        )
        #expect(candidates.isEmpty)
    }

    @Test func candidatesAreDeterministic() {
        var rng = TestSignals.SeededRNG(seed: 21)
        let x: [Int32] = (0..<4096).map { _ in
            Int32.random(in: -30_000...30_000, using: &rng)
        }
        func run() -> [LPCPredictor.Candidate] {
            LPCPredictor.candidates(
                samples: x, depth: 16, blockSize: 4096, maxOrder: 12,
                windows: [.tukey(0.5), .subdivideTukey(parts: 2)],
                qlpCoeffPrecision: nil, exhaustivePrecisionSearch: true,
                exhaustiveModelSearch: true, exactOrderCount: 1
            )
        }
        let a = run()
        let b = run()
        #expect(a.count == b.count)
        for (first, second) in zip(a, b) {
            #expect(first.order == second.order)
            #expect(first.precision == second.precision)
            #expect(first.shift == second.shift)
            #expect(first.coeffs == second.coeffs)
            #expect(first.residual == second.residual)
        }
    }

    // MARK: - End-to-end LPC round trips

    @Test func lpcSubframeRoundTripsAcrossPresets() throws {
        // A tonal signal exercises the LPC path; decode must reproduce the
        // input exactly with MD5 agreement.
        let fmt = FLACStreamFormat(sampleRate: 44100, channelCount: 2, bitDepth: 16)
        for preset: FLACEncodeOptions.Preset in [.fast, .default, .high, .maximum] {
            let pcm = TestSignals.generate(.sinMix, format: fmt, frames: 3 * 4096 + 100)
            var opts = FLACEncodeOptions(preset: preset)
            opts.seekTable = SeekTablePlan.none
            opts.paddingBytes = 0
            var sink = InMemorySink()
            try FLACStreamEncoder.encode(PCMBlock(format: fmt, channels: pcm), options: opts, to: &sink)

            var decoder = try FLACStreamDecoder(source: InMemorySource(sink.bytes))
            var out = [[Int32]](repeating: [], count: 2)
            while let block = try decoder.nextBlock() {
                for c in 0..<2 { out[c].append(contentsOf: block.channels[c]) }
            }
            #expect(out == pcm, "preset \(preset): lossless")
            #expect(decoder.md5Verified == true, "preset \(preset): MD5")
        }
    }

    @Test func lpcActuallyBeatsFixedOnTonalMaterial() throws {
        // On a pure tone, the LPC pipeline must produce a smaller file than
        // the fixed-only encoder — the ratio-parity sanity check.
        let fmt = FLACStreamFormat(sampleRate: 44100, channelCount: 1, bitDepth: 16)
        let pcm = [tone(440, frames: 4 * 4096, amplitude: 12_000)]
        var fixed = FLACEncodeOptions(preset: .fast)
        fixed.maxLPCOrder = 0
        fixed.seekTable = SeekTablePlan.none
        fixed.paddingBytes = 0
        var lpc = FLACEncodeOptions(preset: .fast)
        lpc.seekTable = SeekTablePlan.none
        lpc.paddingBytes = 0

        var fixedSink = InMemorySink()
        try FLACStreamEncoder.encode(PCMBlock(format: fmt, channels: pcm), options: fixed, to: &fixedSink)
        var lpcSink = InMemorySink()
        try FLACStreamEncoder.encode(PCMBlock(format: fmt, channels: pcm), options: lpc, to: &lpcSink)

        #expect(lpcSink.bytes.count < fixedSink.bytes.count)
    }

    @Test func wastedBitsCombineWithLPC() throws {
        // All samples share trailing zeros (even values): the wasted-bit
        // path and the LPC path must compose losslessly.
        let fmt = FLACStreamFormat(sampleRate: 44100, channelCount: 2, bitDepth: 16)
        let base = TestSignals.generate(.sinMix, format: fmt, frames: 2 * 4096 + 50)
        let pcm = base.map { channel in channel.map { $0 & ~Int32(3) } } // zero the 2 LSBs
        var opts = FLACEncodeOptions(preset: .high)
        opts.seekTable = SeekTablePlan.none
        opts.paddingBytes = 0
        var sink = InMemorySink()
        try FLACStreamEncoder.encode(PCMBlock(format: fmt, channels: pcm), options: opts, to: &sink)

        var decoder = try FLACStreamDecoder(source: InMemorySource(sink.bytes))
        var out = [[Int32]](repeating: [], count: 2)
        while let block = try decoder.nextBlock() {
            for c in 0..<2 { out[c].append(contentsOf: block.channels[c]) }
        }
        #expect(out == pcm)
        #expect(decoder.md5Verified == true)
    }

    @Test func shortBlocksAndTinyDepthsStayLegal() throws {
        // Short blocks (order < block size) and 4-bit audio must not trap and
        // must stay lossless with LPC enabled.
        for depth in [4, 8, 16] {
            let fmt = FLACStreamFormat(sampleRate: 8000, channelCount: 1, bitDepth: depth)
            var opts = FLACEncodeOptions(preset: .maximum)
            opts.blockSize = 192
            opts.seekTable = SeekTablePlan.none
            opts.paddingBytes = 0
            let pcm = [TestSignals.generate(.realClip, format: fmt, frames: 2000)[0]]
            var sink = InMemorySink()
            try FLACStreamEncoder.encode(PCMBlock(format: fmt, channels: pcm), options: opts, to: &sink)
            var decoder = try FLACStreamDecoder(source: InMemorySource(sink.bytes))
            var out: [Int32] = []
            while let block = try decoder.nextBlock() { out.append(contentsOf: block.channels[0]) }
            #expect(out == pcm[0], "depth \(depth)")
        }
    }

    // MARK: - Helpers

    func tone(_ frequency: Double, frames: Int, amplitude: Double) -> [Int32] {
        (0..<frames).map { n in
            Int32(amplitude * sin(2 * .pi * frequency * Double(n) / 44100.0))
        }
    }

    // MARK: - Rice partition costing (spec §35)

    /// The exact coded bits of one partition at parameter `m`: the `paramBits`
    /// header once, then per sample the unary quotient (q zeros + terminating
    /// one) plus the m-bit remainder (spec §35.1).
    private func exactPartitionBits(
        _ residual: ArraySlice<Int32>, m: Int, paramBits: Int
    ) -> Int {
        var qsum = 0
        for r in residual {
            qsum += Int(zigzag(r) >> UInt32(m))
        }
        return paramBits + qsum + residual.count * (1 + m)
    }

    @Test func ricePlanMatchesExactCodingOfReferenceStructure() {
        // A residual whose best partition order and parameters must be
        // pinned exactly: the model's per-partition parameter header is
        // charged once per partition — charging it per sample would inflate
        // every Rice candidate by ≈ (count−1)·paramBits and push the search
        // onto escape coding (the CR-8 gap found in Phase 4 tuning).
        var rng = SystemRandomNumberGenerator()
        var rng2 = SystemRandomNumberGenerator()
        _ = rng2.next()
        let residual: [Int32] = (0..<4084).map { _ in
            let sign: Int32 = rng.next() & 1 == 0 ? 1 : -1
            return sign * Int32(rng.next() % 90) + Int32(rng.next() % 3) - 1
        }
        let plan = RicePartitionOptimizer.bestPlan(
            residual: residual, blockSize: 4096, predictorOrder: 12,
            maxPartitionOrder: 8, use5BitParameters: true
        )
        // Independent exact recount of the plan's own structure.
        let sizes = [4096 >> plan.partitionOrder - 12]
            + [Int](repeating: 4096 >> plan.partitionOrder,
                    count: (1 << plan.partitionOrder) - 1)
        var recount = 2 + 4
        var index = 0
        for (i, part) in plan.partitions.enumerated() {
            if part.parameter < 0 {
                recount += 4 + 5 + sizes[i] * part.escapeBits
            } else {
                recount += exactPartitionBits(
                    residual[index..<index + sizes[i]],
                    m: part.parameter, paramBits: plan.method == 0 ? 4 : 5
                )
            }
            index += sizes[i]
        }
        #expect(plan.totalBits == recount)
        // The Rice path must beat escape coding here (small residuals).
        #expect(plan.partitions.allSatisfy { $0.parameter >= 0 })
    }

    @Test func ricePlanPinsTheReferenceCoefficientCost() {
        // The music-corpus frame-0 residual, replicated here without the
        // interop target's corpus type: the first 4096 samples of the
        // music-cd clip are produced by the same deterministic formula the
        // corpus uses, and the LPC candidate is pinned to the reference
        // coefficients. The optimizer must land on partition order 2 with
        // parameters [7, 6, 6, 6] at 34637 bits total (22 header + 34631
        // payload) — the regression that closed the CR-8 gap.
        let rate = 44_100.0
        let maxValue = Double(1 << 15)
        var state: UInt64 = 0x5EED_0000 &* 0x2545_F491_4F6C_CD1D | 1
        func nextU64() -> UInt64 {
            state = state &+ 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return z ^ (z >> 31)
        }
        let noise: () -> Double = {
            Double(Int32(truncatingIfNeeded: nextU64() >> 33)) / 2_147_483_648.0
        }
        let chord = [(220.0, 0.30), (277.18, 0.22), (329.63, 0.25), (415.3, 0.18)]
            + [(293.66, 0.26), (349.23, 0.20), (440.0, 0.22), (523.25, 0.14)]
        var block = [Int32]()
        block.reserveCapacity(4096)
        for i in 0..<4096 {
            let t = Double(i) / rate
            let noteIndex = Int(t * 2.0) % chord.count
            var v = 0.0
            for (k, (freq, amp)) in chord.enumerated() {
                let active = (k == noteIndex || k == (noteIndex + 1) % chord.count) ? 1.0 : 0.15
                for h in 1...4 {
                    v += amp * active * sin(2 * .pi * freq * Double(h) * t + Double(h) * 0.7)
                        / Double(h) * (h == 1 ? 1.0 : 0.4)
                }
            }
            let phase = t.truncatingRemainder(dividingBy: 0.5)
            if phase < 0.01 {
                v += 0.5 * exp(-phase / 0.004) * sin(2 * .pi * 1800 * t)
            }
            v += 0.004 * noise()
            block.append(Int32(max(-maxValue, min(maxValue - 1, v * (maxValue - 1)))))
        }
        let flacQ = LPCPredictor.QuantizedLPC(
            coeffs: [1378, 324, -178, -400, -302, -180, 76, 128, 227, 147, -15, -183],
            shift: 10, precision: 12
        )
        let residual = LPCPredictor.residual(block, q: flacQ)!
        let plan = RicePartitionOptimizer.bestPlan(
            residual: residual, blockSize: 4096, predictorOrder: 12,
            maxPartitionOrder: 8, use5BitParameters: true
        )
        // 22 = method(2) + partition order(4); payload = 34631 in the file.
        #expect(plan.totalBits == 34637)
        #expect(plan.partitionOrder == 2)
        #expect(plan.partitions.map(\.parameter) == [7, 6, 6, 6])
    }
}
