// SPDX-License-Identifier: LGPL-3.0-or-later
import FLACModel
import FLACPrimitives

/// Reads and validates FLAC frame headers (RFC 9639 §9.1, §31.1), resolving
/// every code to a concrete value.
public enum FrameReader {

    /// The 15-bit frame sync code.
    public static let syncCode: UInt64 = 0b111111111111100

    /// The maximum coded frame number (31 bits) and sample number (36 bits).
    static let maxFrameNumber: UInt64 = 0x7FFF_FFFF
    static let maxSampleNumber: UInt64 = 0xF_FFFF_FFFF

    /// Reads a frame header, or returns `nil` at a clean end of stream (a
    /// byte-aligned position with no further bytes).
    ///
    /// The header's CRC-8 byte is consumed but NOT verified here: verification
    /// needs the exact consumed bytes, which the caller collects via
    /// `BitReader.onByteConsumed` and checks after this returns (the
    /// `FLACStreamDecoder` does this; see §31.1 step 6).
    ///
    /// Throws on: a corrupt sync, reserved/forbidden codes, an invalid coded
    /// number, a forbidden block size, or a truncated header.
    public static func readHeader<Source: ByteSource>(
        streamInfo: StreamInfo,
        from r: inout BitReader<Source>
    ) throws -> FrameHeader? {
        let sync: UInt64
        do {
            sync = try r.readBits(15)
        } catch {
            if case FLACError.truncated(expected: 15, got: 0) = error, r.bitPosition % 8 == 0 {
                return nil // the stream ended cleanly between frames
            }
            throw error
        }
        guard sync == syncCode else {
            throw FLACError.invalidFrameHeader("frame sync \(String(sync, radix: 2)) not 0b111111111111100")
        }

        let blockingRaw = try r.readBit()
        let blockingStrategy: FrameHeader.BlockingStrategy = blockingRaw == 0 ? .fixed : .variable

        let blockCode = Int(try r.readBits(4))
        let rateCode = Int(try r.readBits(4))
        let channelCode = Int(try r.readBits(4))
        let depthCode = Int(try r.readBits(3))
        let reserved = try r.readBit()
        guard reserved == 0 else {
            throw FLACError.invalidFrameHeader("reserved header bit not 0")
        }

        // Forbidden and reserved patterns (RFC 9639 Table 1, §18.1).
        guard rateCode != 0b1111 else {
            throw FLACError.forbiddenPattern("sample rate 0b1111")
        }
        guard depthCode != 0b011 else {
            throw FLACError.reservedValue(field: "bit depth code", value: depthCode)
        }
        guard blockCode != 0b0000 else {
            throw FLACError.reservedValue(field: "block size code", value: blockCode)
        }
        guard let assignment = FrameCoding.channelAssignment(fromCode: channelCode) else {
            throw FLACError.reservedValue(field: "channel code", value: channelCode)
        }

        // Coded number (extended UTF-8, RFC 9639 §9.1.5).
        let codedNumber = try readCodedNumber(from: &r)
        switch blockingStrategy {
        case .fixed:
            guard codedNumber <= Self.maxFrameNumber else {
                throw FLACError.invalidFrameHeader("frame number \(codedNumber) exceeds 31 bits")
            }
        case .variable:
            guard codedNumber <= Self.maxSampleNumber else {
                throw FLACError.invalidFrameHeader("sample number \(codedNumber) exceeds 36 bits")
            }
        }

        // Uncommon block size (RFC 9639 §9.1.6).
        let blockSize: Int
        if blockCode == 0b0110 || blockCode == 0b0111 {
            let bits = blockCode == 0b0110 ? 8 : 16
            let stored = Int(try r.readBits(bits))
            guard let size = FrameCoding.uncommonBlockSize(storedValue: stored, bits: bits) else {
                throw FLACError.forbiddenPattern("block size 65536")
            }
            blockSize = size
        } else if let size = FrameCoding.blockSize(fromCode: blockCode) {
            blockSize = size
        } else {
            throw FLACError.reservedValue(field: "block size code", value: blockCode)
        }

        // Sample rate (RFC 9639 §9.1.2, §9.1.7).
        let sampleRate: Int
        if rateCode == 0b0000 {
            sampleRate = streamInfo.sampleRate
        } else if let mode = FrameCoding.uncommonRateCode(rateCode) {
            switch mode {
            case .kilohertz: sampleRate = Int(try r.readBits(8)) * 1000
            case .hertz: sampleRate = Int(try r.readBits(16))
            case .hertzPerTen: sampleRate = Int(try r.readBits(16)) * 10
            }
        } else if let rate = FrameCoding.sampleRate(fromCode: rateCode) {
            sampleRate = rate
        } else {
            throw FLACError.reservedValue(field: "sample rate code", value: rateCode)
        }

        // Bit depth (RFC 9639 §9.1.4).
        let bitDepth: Int
        if depthCode == 0b000 {
            bitDepth = streamInfo.bitDepth
        } else if let depth = FrameCoding.bitDepth(fromCode: depthCode) {
            bitDepth = depth
        } else {
            throw FLACError.reservedValue(field: "bit depth code", value: depthCode)
        }

        // Header CRC-8 byte (RFC 9639 §9.1.8). Consumed here so the stream
        // position advances; the value is verified by the caller against the
        // collected header bytes.
        _ = try r.readByte()

        return FrameHeader(
            blockingStrategy: blockingStrategy,
            blockSize: blockSize,
            sampleRate: sampleRate,
            channelAssignment: assignment,
            bitDepth: bitDepth,
            codedNumber: codedNumber
        )
    }
}
