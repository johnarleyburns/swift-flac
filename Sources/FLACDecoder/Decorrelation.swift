// SPDX-License-Identifier: LGPL-3.0-or-later
import FLACModel
import FLACPrimitives

/// Reverses interchannel decorrelation (RFC 9639 §4.2, §36.1), producing
/// independent channels from the decoded subblocks. Callers MUST apply
/// wasted-bit left shifts to each subblock *before* calling this.
///
/// Mid-side reconstruction restores the sum's shifted-out LSB from the side
/// channel's parity: `m = (mid << 1) | (side & 1)`, then
/// `L = (m + side) >> 1`, `R = (m − side) >> 1`. All arithmetic is `Int64`
/// because a side channel carries `bitDepth + 1` bits (up to 33).
public enum Decorrelation {

    /// Reconstructs independent channels and narrows them to `Int32`, throwing
    /// `residualOutOfRange` if any reconstructed sample falls outside the
    /// frame's declared bit depth (a corrupt or non-conformant stream; spec
    /// §48).
    public static func reconstruct(
        assignment: ChannelAssignment,
        bitDepth: Int,
        subblocks: [[Int64]]
    ) throws -> [[Int32]] {
        let low = -(Int64(1) << Int64(bitDepth - 1))
        let high = (Int64(1) << Int64(bitDepth - 1)) - 1

        func narrow(_ samples: [Int64]) throws -> [Int32] {
            var out = [Int32]()
            out.reserveCapacity(samples.count)
            for value in samples {
                guard value >= low && value <= high else {
                    throw FLACError.residualOutOfRange
                }
                out.append(Int32(value))
            }
            return out
        }

        switch assignment {
        case .mono, .independent:
            return try subblocks.map { try narrow($0) }

        case .leftSide:
            // Subframe 0 = left, subframe 1 = side (left − right); right = left − side.
            let left = subblocks[0]
            let side = subblocks[1]
            var out = [[Int32]]()
            out.reserveCapacity(2)
            out.append(try narrow(left))
            var right = [Int32]()
            right.reserveCapacity(left.count)
            for i in 0..<left.count {
                let value = left[i] - side[i]
                guard value >= low && value <= high else {
                    throw FLACError.residualOutOfRange
                }
                right.append(Int32(value))
            }
            out.append(right)
            return out

        case .sideRight:
            // Subframe 0 = side (left − right), subframe 1 = right; left = side + right.
            let side = subblocks[0]
            let right = subblocks[1]
            var left = [Int32]()
            left.reserveCapacity(right.count)
            for i in 0..<right.count {
                let value = side[i] + right[i]
                guard value >= low && value <= high else {
                    throw FLACError.residualOutOfRange
                }
                left.append(Int32(value))
            }
            return [left, try narrow(right)]

        case .midSide:
            // Subframe 0 = mid = (L+R)>>1, subframe 1 = side = L−R.
            let mid = subblocks[0]
            let side = subblocks[1]
            var left = [Int32]()
            var right = [Int32]()
            left.reserveCapacity(mid.count)
            right.reserveCapacity(mid.count)
            for i in 0..<mid.count {
                var sum = mid[i] << 1
                let difference = side[i]
                sum |= difference & 1 // restore the shifted-out LSB via parity
                let l = (sum + difference) >> 1
                let r = (sum - difference) >> 1
                guard l >= low && l <= high && r >= low && r <= high else {
                    throw FLACError.residualOutOfRange
                }
                left.append(Int32(l))
                right.append(Int32(r))
            }
            return [left, right]
        }
    }
}
