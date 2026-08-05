// SPDX-License-Identifier: LGPL-3.0-or-later
//
// Fixtures transcribed from RFC 9639 Appendix D — the three fully worked
// decoding examples. Every byte is copied verbatim from the RFC's hex dumps
// (§D.1.1, §D.2.1, §D.3.1); expected PCM and MD5s come from the RFC's
// decoding tables (§D.1.4, §D.2.9, §D.3.4) and STREAMINFO listings.

enum RFCVectors {

    // MARK: - Example 1

    /// Two-channel, one-sample stream (RFC §D.1.1). 60 bytes.
    static let example1Hex =
        "664c6143" + // fLaC
        "80000022" + // last, STREAMINFO, 34 bytes
        "10001000" + // min = max block size 4096
        "00000f" + // min frame size 15
        "00000f" + // max frame size 15
        "0ac442f0" + // 44100 Hz, 2 channels, 16-bit (20+3+5 bits across bytes)
        "00000001" + // total samples = 1
        "3e84b41807dc690307586a3dad1a2e0f" + // MD5
        "fff8" + // frame sync + fixed blocking strategy
        "69" + // block code 0110 (8-bit uncommon), rate 44.1 kHz
        "18" + // 2 channels independent, 16-bit, reserved 0
        "00" + // frame number 0
        "00" + // block size 1
        "bf" + // header CRC-8
        "03" + // subframe 1: 0, verbatim, wasted flag set
        "58fd" + // unary 01 (2 wasted bits) + 14-bit sample 6397
        "03" + // subframe 2: 0, verbatim, wasted flag set
        "128b" + // unary 0001 (4 wasted bits) + 12-bit sample 651
        "aa9a" // frame CRC-16

    /// L = 25588 (6397 << 2), R = 10416 (651 << 4) — RFC §D.1.4.
    static let example1ExpectedPCM: [[Int32]] = [[25588], [10416]]
    static let example1MD5: [UInt8] = hexBytes("3e84b41807dc690307586a3dad1a2e0f")

    // MARK: - Example 2

    /// Stereo, 19 samples, side-right decorrelation, fixed order-1
    /// predictors, plus seek table / vorbis comment / padding metadata
    /// (RFC §D.2.1). 228 bytes, transcribed row by row from §D.2.1.
    static let example2Hex =
        // Metadata region (0x00–0x87).
        "664c6143" + // fLaC
        "00000022" + // not last, STREAMINFO, 34 bytes
        "00100010" + // min = max block size 16
        "000017" + // min frame size 23
        "000044" + // max frame size 68
        "0ac442f0" + // 44100 Hz, 2 channels, 16-bit
        "00000013" + // total samples = 19
        "d5b0564975e98b8d8b930422757b8103" + // MD5
        "03000012" + // not last, SEEKTABLE, 18 bytes
        "0000000000000000" + // seek point: sample 0
        "0000000000000000" + // seek point: offset 0
        "0010" + // seek point: frame samples 16
        "0400003a" + // not last, VORBIS_COMMENT, 58 bytes
        "20000000" + // vendor length 32 (little-endian)
        "7265666572656e6365206c6962464c414320312e332e33203230313930383034" + // "reference libFLAC 1.3.3 20190804"
        "01000000" + // 1 field
        "0e000000" + // field length 14 (little-endian)
        "5449544c453d" + // "TITLE="
        "d7a9d79cd795d79d" + // Hebrew "שלום" (U+05E9 U+05DC U+05D5 U+05DD)
        "81000006" + // last, PADDING, 6 bytes
        "000000000000" + // padding bytes
        // Frame 0 (0x88–0xCB, 68 bytes): block 16, side-right stereo.
        "fff8" + // sync + fixed blocking
        "69" + // block code 0110 (8-bit uncommon), rate 44.1 kHz
        "98" + // side-right stereo, 16-bit, reserved 0
        "00" + // frame number 0
        "0f" + // block size 16
        "99" + // header CRC-8
        "1208670162" + // subframe 0 (side, 17-bit): 0|001001|0, warm-up 4302
        "3d1442998f5df70d6fe00c17caeb2100" + // coded residual (15 samples, m=11)
        "0ee7a77a24a1590c1217b603097b784f" +
        "aa9a33d285e070ad5b1b4851b4010d99" +
        "d2cd1a68f1e6b8" + // (residual tail)
        "10" + // frame 0 CRC-16 high byte (b8 10)
        // Frame 1 (0xCC–0xE3, 24 bytes): block 3, independent stereo.
        "fff8" + // sync + fixed blocking
        "69" + // block code 0110, rate 44.1 kHz
        "18" + // 2 channels independent, 16-bit
        "01" + // frame number 1
        "02" + // block size 3
        "a4" + // header CRC-8
        "02c382c40bc14a" + // subframe 1: verbatim, 3 × 16-bit samples
        "03ee48dd03b67c13" + // subframe 2: verbatim, 1 wasted bit, 3 × 15-bit
        "30" // frame 1 CRC-16 (file ends at 0xE3)

    /// Expected PCM (planar), derived from the RFC's interleaved LE MD5
    /// input bytes (§D.2.9).
    static let example2ExpectedPCM: [[Int32]] = planar16(fromLEHex:
        "8428B617" + "79463129" + "5E3A2722" + "D445D128" + "0B3DB723" + "EB45DF28" +
        "723F1E25" + "9D464929" + "B8417026" + "5747B829" + "8F438127" + "AEC714DF" +
        "9FC441DD" + "54C7E4DE" + "A5C440DD" + "1EC633DE" + "82C390DC" + "0BC402DD" +
        "4AC13EDB",
        channels: 2)
    static let example2MD5: [UInt8] = hexBytes("d5b0564975e98b8d8b930422757b8103")

    // MARK: - Example 3

    /// Mono, 8-bit, 24 samples, LPC order-3 with 4 residual partitions and an
    /// escape (RFC §D.3.1). 73 bytes.
    static let example3Hex =
        "664c6143" + // fLaC
        "80000022" + // last, STREAMINFO, 34 bytes
        "10001000" + // min = max block size 4096
        "00001f" + // min frame size 31
        "00001f" + // max frame size 31
        "07d00070" + // 32000 Hz, 1 channel, 8-bit
        "00000018" + // total samples = 24
        "f8f9e396f5cbcfc6dc807f9977906b32" + // MD5
        "fff8" + // frame: sync + fixed blocking
        "68" + // block code 0110, rate 32 kHz
        "02" + // mono, 8-bit
        "00" + // frame number 0
        "17" + // block size 24
        "e9" + // header CRC-8
        "44" + // subframe: 0, LPC order 3, no wasted bits
        "004f6f" + // warm-ups 0, 79, 111
        "31" + // precision − 1 = 3, shift = 2
        "3d10" + // coefficients 7, −6, 2
        "47d227cb6d090831452bdc28222280" + // coded residual (4 partitions, one escaped)
        "57a3" // frame CRC-16

    /// Expected PCM (mono, 8-bit sign-extended), from RFC §D.3.4 Table 49.
    static let example3ExpectedPCM: [[Int32]] = [[
        0, 79, 111, 78, 8, -61, -90, -68, -13, 42, 67, 53,
        13, -27, -46, -38, -12, 14, 24, 19, 6, -4, -5, 0,
    ]]
    static let example3MD5: [UInt8] = hexBytes("f8f9e396f5cbcfc6dc807f9977906b32")

    // MARK: - Byte helpers

    /// Decodes a contiguous hex string into bytes.
    static func hexBytes(_ hex: String) -> [UInt8] {
        var out = [UInt8]()
        out.reserveCapacity(hex.count / 2)
        var index = hex.startIndex
        while index < hex.endIndex {
            let next = hex.index(index, offsetBy: 2)
            out.append(UInt8(hex[index..<next], radix: 16)!)
            index = next
        }
        return out
    }

    /// Decodes interleaved little-endian 16-bit sample bytes into planar
    /// `Int32` channels.
    static func planar16(fromLEHex hex: String, channels: Int) -> [[Int32]] {
        let bytes = hexBytes(hex)
        var out = [[Int32]](repeating: [], count: channels)
        let frameBytes = channels * 2
        for i in stride(from: 0, to: bytes.count, by: frameBytes) {
            for ch in 0..<channels {
                let base = i + ch * 2
                let value = UInt16(bytes[base]) | (UInt16(bytes[base + 1]) << 8)
                out[ch].append(Int32(Int16(bitPattern: value)))
            }
        }
        return out
    }
}
