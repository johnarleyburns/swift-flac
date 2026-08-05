// SPDX-License-Identifier: LGPL-3.0-or-later
//
// A minimal hand-rolled FLAC *writer* used only by the decoder tests to build
// whole streams with known content and correct CRCs. It is deliberately
// limited (constant/verbatim/fixed-order-2 subframes, single partition, Rice
// m=0 or escape) — the production encoder arrives in a later phase.

import Foundation
@testable import FLACModel
@testable import FLACPrimitives

enum TestStream {

    /// How a subframe should be coded.
    enum SubframeMode: Sendable {
        /// Constant when all samples are equal, else fixed order 2 (escaping
        /// when the residual is all zero), else verbatim.
        case auto
        case verbatim
        case fixed2
    }

    /// One frame: the subframes exactly as they appear on the wire (side
    /// channels already widened to `depth + 1`), plus the frame's channel
    /// code and the subframe depths.
    struct Frame {
        var frameNumber: UInt64
        var blockSize: Int
        var channelCode: Int
        var subframes: [(samples: [Int32], depth: Int)]
        var modes: [SubframeMode]
        var bitDepth: Int
        /// Rate code override; nil uses the 44.1 kHz code. Use `0b0000` to
        /// defer the rate to STREAMINFO (e.g. non-audio rate-0 streams).
        var rateCode: Int? = nil
        /// When non-nil, the frame uses variable blocking and the coded
        /// number is this first-sample number (RFC 9639 §9.1.5).
        var sampleNumber: UInt64? = nil
    }

    /// Builds a complete stream: `fLaC` + STREAMINFO (+ optional SEEKTABLE) +
    /// frames.
    static func makeStream(
        minBlockSize: Int,
        maxBlockSize: Int,
        sampleRate: Int,
        channelCount: Int,
        bitDepth: Int,
        totalSamples: Int64,
        md5: [UInt8],
        frames: [Frame],
        seekTable: SeekTable? = nil
    ) -> [UInt8] {
        var bytes = [UInt8]([0x66, 0x4C, 0x61, 0x43]) // "fLaC"
        bytes.append(contentsOf: streamInfoBlock(
            minBlockSize: minBlockSize,
            maxBlockSize: maxBlockSize,
            sampleRate: sampleRate,
            channelCount: channelCount,
            bitDepth: bitDepth,
            totalSamples: totalSamples,
            md5: md5,
            isLast: seekTable == nil
        ))
        if let table = seekTable {
            bytes.append(contentsOf: seekTableBlock(table))
        }
        for frame in frames {
            bytes.append(contentsOf: frameBytes(frame))
        }
        return bytes
    }

    static func seekTableBlock(_ table: SeekTable) -> [UInt8] {
        var w = BitWriter()
        w.writeBit(1) // last metadata block
        w.writeBits(3, 7) // SEEKTABLE
        w.writeBits(UInt64(table.points.count * 18), 24)
        for point in table.points {
            w.writeBitsWide(point.sampleNumber, 64)
            w.writeBitsWide(point.byteOffset, 64)
            w.writeBits(UInt64(point.frameSamples), 16)
        }
        return w.bytes
    }

    /// Byte offset of each frame's header, relative to the first frame
    /// header — the offsets a seek table must record (RFC 9639 §8.5).
    static func frameOffsets(_ frames: [Frame]) -> [Int64] {
        var offsets: [Int64] = []
        var acc: Int64 = 0
        for frame in frames {
            offsets.append(acc)
            acc += Int64(frameBytes(frame).count)
        }
        return offsets
    }

    static func streamInfoBlock(
        minBlockSize: Int,
        maxBlockSize: Int,
        sampleRate: Int,
        channelCount: Int,
        bitDepth: Int,
        totalSamples: Int64,
        md5: [UInt8],
        isLast: Bool = true
    ) -> [UInt8] {
        var w = BitWriter()
        w.writeBit(isLast ? 1 : 0)
        w.writeBits(0, 7) // STREAMINFO
        w.writeBits(34, 24)
        w.writeBits(UInt64(minBlockSize), 16)
        w.writeBits(UInt64(maxBlockSize), 16)
        w.writeBits(0, 24) // min frame size unknown
        w.writeBits(0, 24) // max frame size unknown
        w.writeBits(UInt64(sampleRate), 20)
        w.writeBits(UInt64(channelCount - 1), 3)
        w.writeBits(UInt64(bitDepth - 1), 5)
        w.writeBits(UInt64(bitPattern: totalSamples), 36)
        for byte in md5 { w.writeBits(UInt64(byte), 8) }
        return w.bytes
    }

    static func frameBytes(_ frame: Frame) -> [UInt8] {
        var w = BitWriter()
        w.writeBits(0b111111111111100, 15) // sync
        w.writeBit(frame.sampleNumber == nil ? 0 : 1) // blocking strategy
        let blockCode: Int
        if frame.blockSize == 192 { blockCode = 0b0001 }
        else if let common = FrameCoding.blockSizeCode(for: frame.blockSize) { blockCode = common }
        else { blockCode = frame.blockSize <= 256 ? 0b0110 : 0b0111 }
        w.writeBits(UInt64(blockCode), 4)
        let rateCode: Int
        if let override = frame.rateCode {
            rateCode = override
        } else if let code = FrameCoding.sampleRateCode(for: 44100) {
            rateCode = code
        } else {
            fatalError("test builder assumes rate 44100")
        }
        w.writeBits(UInt64(rateCode), 4)
        w.writeBits(UInt64(frame.channelCode), 4)
        guard let depthCode = FrameCoding.bitDepthCode(for: frame.bitDepth) else {
            fatalError("test builder assumes a coded depth")
        }
        w.writeBits(UInt64(depthCode), 3)
        w.writeBit(0) // reserved
        writeCodedNumber(frame.sampleNumber ?? frame.frameNumber, into: &w)
        if blockCode == 0b0110 {
            w.writeBits(UInt64(frame.blockSize - 1), 8)
        } else if blockCode == 0b0111 {
            w.writeBits(UInt64(frame.blockSize - 1), 16)
        }
        var headerCRC = CRC8()
        headerCRC.update(w.bytes)
        w.writeBits(UInt64(headerCRC.value), 8)

        for (index, subframe) in frame.subframes.enumerated() {
            let mode = index < frame.modes.count ? frame.modes[index] : .auto
            writeSubframe(subframe.samples, depth: subframe.depth, mode: mode, into: &w)
        }
        w.alignToByte()
        var frameCRC = CRC16()
        frameCRC.update(w.bytes)
        w.writeBits(UInt64(frameCRC.value), 16)
        return w.bytes
    }

    static func writeSubframe(_ samples: [Int32], depth: Int, mode: SubframeMode, into w: inout BitWriter) {
        let isConstant = samples.allSatisfy { $0 == samples[0] }
        w.writeBit(0) // mandatory zero
        if isConstant && mode != .verbatim {
            w.writeBits(0b000000, 6) // constant
            w.writeBit(0) // no wasted bits
            w.writeSigned(Int64(samples[0]), depth)
            return
        }
        if mode == .fixed2 || (mode == .auto && fitsFixed2(samples)) {
            w.writeBits(0b001010, 6) // fixed order 2
            w.writeBit(0)
            w.writeSigned(Int64(samples[0]), depth)
            w.writeSigned(Int64(samples[1]), depth)
            var residual = [Int64]()
            residual.reserveCapacity(samples.count - 2)
            var allZero = true
            for n in 2..<samples.count {
                let r = Int64(samples[n]) - 2 * Int64(samples[n - 1]) + Int64(samples[n - 2])
                residual.append(r)
                allZero = allZero && r == 0
            }
            w.writeBits(0b00, 2) // 4-bit Rice parameters
            w.writeBits(0, 4) // partition order 0
            if allZero {
                w.writeBits(0b1111, 4) // escape
                w.writeBits(0, 5) // b = 0
            } else {
                w.writeBits(0, 4) // Rice parameter 0
                for r in residual {
                    let folded: Int64 = r >= 0 ? 2 * r : -2 * r - 1
                    w.writeUnary(UInt64(folded))
                }
            }
            return
        }
        w.writeBits(0b000001, 6) // verbatim
        w.writeBit(0)
        for sample in samples {
            w.writeSigned(Int64(sample), depth)
        }
    }

    private static func fitsFixed2(_ samples: [Int32]) -> Bool {
        guard samples.count > 2 else { return true }
        for n in 2..<samples.count {
            let r = Int64(samples[n]) - 2 * Int64(samples[n - 1]) + Int64(samples[n - 2])
            if r < -1024 || r > 1024 { return false }
        }
        return true
    }
}
