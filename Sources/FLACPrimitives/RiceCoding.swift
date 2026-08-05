// SPDX-License-Identifier: LGPL-3.0-or-later

/// Maps a signed residual to an unsigned "folded" value (zigzag):
/// `r ≥ 0 → 2r`; `r < 0 → −2r − 1`. Branchless: `(r &<< 1) ^ (r >> 31)`
/// with a wrapping shift (the arithmetic right shift supplies the all-ones
/// mask for negatives), so the largest legal residual (`2³¹ − 1`) cannot
/// overflow.
@inline(__always)
public func zigzag(_ r: Int32) -> UInt32 {
    UInt32(bitPattern: (r &<< 1) ^ (r >> 31))
}

/// Inverse of `zigzag`: even `u → u/2`; odd `u → −(u+1)/2`.
@inline(__always)
public func unzigzag(_ u: UInt32) -> Int32 {
    Int32(bitPattern: (u >> 1) ^ (0 &- (u & 1)))
}

/// Encode one partition's residuals with Rice parameter `m` into the writer.
/// Each residual is zigzag-folded, then written as `q` unary bits (zeros then
/// a one) followed by the `m`-bit binary tail.
public func riceEncodePartition(_ residuals: ArraySlice<Int32>, m: Int, into w: inout BitWriter) {
    precondition(m >= 0 && m <= 30, "Rice parameter must be in 0...30")
    for r in residuals {
        let u = zigzag(r)
        let q = UInt64(u >> UInt32(m))
        w.writeUnary(q)
        if m > 0 {
            w.writeBits(UInt64(u & ((UInt32(1) << UInt32(m)) - 1)), m)
        }
    }
}

/// Decode `count` residuals coded with Rice parameter `m` from the reader.
public func riceDecodePartition(count: Int, m: Int, from r: inout BitReader<some ByteSource>) throws -> [Int32] {
    precondition(m >= 0 && m <= 30, "Rice parameter must be in 0...30")
    var out = [Int32]()
    out.reserveCapacity(count)
    for _ in 0..<count {
        let q = try r.readUnary()
        let tail = m > 0 ? try r.readBits(m) : 0
        let u = UInt32(truncatingIfNeeded: (q << UInt64(m)) | tail)
        out.append(unzigzag(u))
    }
    return out
}
