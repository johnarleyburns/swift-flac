// SPDX-License-Identifier: LGPL-3.0-or-later
import Testing
@testable import FLACPrimitives

@Suite struct MD5Tests {

    @Test(arguments: [
        ("", "d41d8cd98f00b204e9800998ecf8427e"),
        ("abc", "900150983cd24fb0d6963f7d28e17f72"),
        ("The quick brown fox jumps over the lazy dog", "9e107d9d372bb6826bd81d3542a419d6"),
        ("a", "0cc175b9c0f1b6a831c399e269772661"),
        ("message digest", "f96b697d7cb7938d525a2f31aaf161d0"),
        ("abcdefghijklmnopqrstuvwxyz", "c3fcd3d76192e4007dfb496cca67e13b"),
        ("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789", "d174ab98d277d9f5a5611c2c9f419d9f"),
    ])
    func md5MatchesRFC1321Vectors(_ input: String, _ hex: String) {
        var m = MD5()
        m.update(Array(input.utf8))
        #expect(m.finalize().hexString == hex)
    }

    @Test func streamingUpdatesMatchSingleShot() {
        let bytes = (0..<300).map { UInt8($0 & 0xFF) }
        var one = MD5()
        one.update(bytes)
        let expected = one.finalize()

        var chunked = MD5()
        for i in stride(from: 0, to: bytes.count, by: 7) {
            chunked.update(Array(bytes[i..<min(i + 7, bytes.count)]))
        }
        #expect(chunked.finalize() == expected)
    }

    @Test func interleavedFeederSignExtends() {
        // 1 channel, 12-bit, one negative sample → two LE bytes with 0xF high
        // nibble sign-extended: -1 → 0xFF 0xFF.
        var m = MD5()
        md5AppendPlanar([[-1]], bitDepth: 12, into: &m)
        var ref = MD5()
        ref.update([0xFF, 0xFF])
        #expect(m.finalize() == ref.finalize())
    }

    @Test func interleavedFeederInterleavesChannels() {
        // 2 channels, 8-bit: ch0 = [1, 2], ch1 = [3, 4] → bytes 1, 3, 2, 4.
        var m = MD5()
        md5AppendPlanar([[1, 2], [3, 4]], bitDepth: 8, into: &m)
        var ref = MD5()
        ref.update([1, 3, 2, 4])
        #expect(m.finalize() == ref.finalize())
    }

    @Test func interleavedFeederOddBytesPerSample() {
        // 1 channel, 20-bit: sample 0x7ABCD sign-extends to 3 bytes LE:
        // CD AB 07.
        var m = MD5()
        md5AppendPlanar([[0x7ABCD]], bitDepth: 20, into: &m)
        var ref = MD5()
        ref.update([0xCD, 0xAB, 0x07])
        #expect(m.finalize() == ref.finalize())
    }
}
