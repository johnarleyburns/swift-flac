// SPDX-License-Identifier: LGPL-3.0-or-later
//
// The deterministic PCM generator behind the §44 round-trip matrix: each
// signal archetype is reproducible from a fixed seed, so failures replay.

import Foundation
import FLACModel

/// The signal archetypes of spec §44.
enum Signal: String, CaseIterable, CustomStringConvertible {
    case silence = "silence"
    case dc = "dc"
    case fullScaleSquare = "fullScaleSquare"
    case impulse = "impulse"
    case whiteNoise = "whiteNoise"
    case sinMix = "sinMix"
    case ramp = "ramp"
    case realClip = "realClip"

    var description: String { rawValue }
}

enum TestSignals {

    /// A deterministic splitmix64 generator so failures replay.
    struct SeededRNG: RandomNumberGenerator {
        var state: UInt64
        init(seed: UInt64) { state = seed &* 0x2545_F491_4F6C_CD1D | 1 }
        mutating func next() -> UInt64 {
            state = state &+ 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return z ^ (z >> 31)
        }
    }

    /// Generates `frames` samples per channel for the signal, scaled to the
    /// format's bit depth and deterministically seeded per signal type.
    static func generate(_ signal: Signal, format: FLACStreamFormat, frames: Int) -> [[Int32]] {
        let maxValue = Int64(1) << Int64(format.bitDepth - 1)
        func clamp(_ v: Int64) -> Int32 {
            Int32(Swift.max(-maxValue, Swift.min(maxValue - 1, v)))
        }
        var rng = SeededRNG(seed: UInt64(Signal.allCases.firstIndex(of: signal) ?? 0))
        let channels = format.channelCount
        let step = (maxValue * 2) / 4096
        return (0..<channels).map { channel in
            (0..<frames).map { i in
                let value: Int64
                switch signal {
                case .silence:
                    value = 0
                case .dc:
                    value = maxValue / 2
                case .fullScaleSquare:
                    value = i % 2 == 0 ? maxValue - 1 : -maxValue
                case .impulse:
                    if i == 0 || i == frames / 2 || i == frames - 1 {
                        value = maxValue - 1
                    } else if i == 1 || i == frames / 2 + 1 {
                        value = -maxValue
                    } else {
                        value = 0
                    }
                case .whiteNoise:
                    value = Int64(Int32(truncatingIfNeeded: rng.next() >> 33)) * step / 512
                case .sinMix:
                    let t = Double(i) / 44100
                    let a = 0.5 * sin(2 * .pi * 440 * t + Double(channel))
                    let b = 0.3 * sin(2 * .pi * 1200 * t)
                    let c = 0.2 * sin(2 * .pi * 60 * t)
                    value = Int64((a + b + c) * Double(maxValue - 1))
                case .ramp:
                    let period = 2 * maxValue
                    let wrapped = (Int64(i) * 7) % period
                    value = wrapped >= maxValue ? wrapped - period : wrapped
                case .realClip:
                    let t = Double(i) / 44100
                    let voice = sin(2 * .pi * 220 * t) * (0.4 + 0.3 * sin(2 * .pi * 1.7 * t))
                    let noise = Double(Int32(truncatingIfNeeded: rng.next() >> 33)) / 2_147_483_648.0
                    let v = i % 5000 < 4300 ? voice + 0.15 * noise : 0.05 * noise
                    value = Int64(v * Double(maxValue - 1))
                }
                return clamp(value)
            }
        }
    }
}
