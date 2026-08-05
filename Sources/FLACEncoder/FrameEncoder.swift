// SPDX-License-Identifier: LGPL-3.0-or-later
import FLACModel
import FLACPrimitives

/// Frame-header encoding (spec §31.2): the smallest legal encoding of the
/// block size, sample rate, channel assignment, bit depth, and coded number,
/// with the CRC-8 computed over the buffered header bytes.
enum FrameEncoder {

    /// The maximum coded frame number (31 bits, RFC 9639 §9.1.5).
    static let maxFrameNumber: UInt64 = 0x7FFF_FFFF

    /// Writes a fixed-blocking frame header into `w` and returns the channel
    /// assignment it declared. Sample rates and bit depths without a common
    /// code are deferred to STREAMINFO (code `0b0000`) — legal outside
    /// forced-subset mode, which rejects them earlier (spec §31.2).
    static func writeHeader(
        blockSize: Int,
        sampleRate: Int,
        channelAssignment: ChannelAssignment,
        bitDepth: Int,
        frameNumber: UInt64,
        into w: inout BitWriter
    ) throws {
        guard frameNumber <= maxFrameNumber else {
            throw FLACError.unsupported("frame number \(frameNumber) exceeds 31 bits")
        }
        guard let channelCode = FrameCoding.channelAssignmentCode(for: channelAssignment) else {
            throw FLACError.unsupported("no channel code for \(channelAssignment)")
        }

        w.writeBits(0b111111111111100, 15) // sync
        w.writeBit(0) // fixed blocking

        // Block-size code: a common code when one exists, else the uncommon
        // 8-/16-bit stored form (RFC 9639 §9.1.1, §9.1.6).
        let blockCode: Int
        if let common = FrameCoding.blockSizeCode(for: blockSize) {
            blockCode = common
        } else if blockSize <= 256 {
            blockCode = 0b0110
        } else {
            blockCode = 0b0111
        }
        w.writeBits(UInt64(blockCode), 4)

        // Sample-rate code: common, else uncommon kHz/Hz/(Hz÷10), else defer
        // to STREAMINFO.
        let rateCode: Int
        if let common = FrameCoding.sampleRateCode(for: sampleRate) {
            rateCode = common
        } else if sampleRate > 0, sampleRate % 1000 == 0, sampleRate / 1000 <= 255 {
            rateCode = 0b1100 // u(8) kHz
        } else if sampleRate <= 65_535 {
            rateCode = 0b1101 // u(16) Hz
        } else if sampleRate % 10 == 0, sampleRate / 10 <= 65_535 {
            rateCode = 0b1110 // u(16) Hz÷10
        } else {
            rateCode = 0b0000 // deferred to STREAMINFO
        }
        w.writeBits(UInt64(rateCode), 4)

        w.writeBits(UInt64(channelCode), 4)

        // Bit-depth code: a common code, else defer to STREAMINFO.
        let depthCode = FrameCoding.bitDepthCode(for: bitDepth) ?? 0b0000
        w.writeBits(UInt64(depthCode), 3)
        w.writeBit(0) // reserved

        // Coded number: the frame number for fixed blocking (spec §31.3).
        writeCodedNumber(frameNumber, into: &w)

        if blockCode == 0b0110 {
            w.writeBits(UInt64(blockSize - 1), 8)
        } else if blockCode == 0b0111 {
            w.writeBits(UInt64(blockSize - 1), 16)
        }
        if rateCode == 0b1100 {
            w.writeBits(UInt64(sampleRate / 1000), 8)
        } else if rateCode == 0b1101 {
            w.writeBits(UInt64(sampleRate), 16)
        } else if rateCode == 0b1110 {
            w.writeBits(UInt64(sampleRate / 10), 16)
        }

        // CRC-8 over the header bytes so far (RFC 9639 §9.1.8).
        var crc = CRC8()
        crc.update(w.bytes)
        w.writeBits(UInt64(crc.value), 8)
    }
}
