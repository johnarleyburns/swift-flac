// SPDX-License-Identifier: LGPL-3.0-or-later

/// Appends one block of planar `Int32` PCM to `md5` in FLAC's MD5 message
/// order (RFC 9639 §8.2): samples interleaved per interchannel sample
/// (ch0 s0, ch1 s0, ch0 s1, …), each signed little-endian, sign-extended to
/// `ceil(bitDepth/8)` bytes.
///
/// Sign-extension is automatic: `Int32` right shifts are arithmetic, so
/// negative samples emit `0xFF` high bytes exactly as the rule requires.
public func md5AppendPlanar(_ channels: [[Int32]], bitDepth: Int, into md5: inout MD5) {
    let bytesPerSample = (bitDepth + 7) / 8
    let n = channels.first?.count ?? 0
    guard bytesPerSample >= 1 && bytesPerSample <= 4, n > 0 else { return }
    let total = bytesPerSample * channels.count * n
    var scratch = [UInt8](repeating: 0, count: total)
    var o = 0
    for i in 0..<n {
        for ch in channels {
            let v = ch[i]
            for b in 0..<bytesPerSample {
                scratch[o + b] = UInt8((v >> (8 * b)) & 0xFF)
            }
            o += bytesPerSample
        }
    }
    scratch.withUnsafeBytes { md5.update($0) }
}
