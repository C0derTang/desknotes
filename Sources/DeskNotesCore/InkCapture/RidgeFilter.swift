import Foundation

/// Thin-dark-line detector shared by the ink-onset labeler and ink capture: a pixel is on a ridge when it is darker
/// than *both* samples at `distance` along some direction (horizontal, vertical or a diagonal). Soft shadows, shadow
/// edges and flat regions score ~0; lines up to about `2 * distance - 2` pixels wide score high.
enum RidgeFilter {
    /// Side offsets (horizontal, vertical, two diagonals) at `distance` for a buffer of row stride `stride`.
    static func offsets(distance d: Int, stride: Int) -> (Int, Int, Int, Int) {
        let dd = max(1, Int((Double(d) / 2.0.squareRoot()).rounded()))
        return (d, d * stride, dd + dd * stride, dd - dd * stride)
    }

    /// Max over the 4 directions of `1 − center / min(side₁, side₂)`, clamped at 0 (8-bit samples).
    @inline(__always) static func contrast(
        _ px: UnsafeBufferPointer<UInt8>, _ i: Int, _ o: (Int, Int, Int, Int)
    ) -> Float {
        let c = Float(px[i])
        var best: Float = 0
        func side(_ off: Int) {
            let s = Float(min(px[i + off], px[i - off]))
            if s > c { best = max(best, 1 - c / s) }
        }
        side(o.0)
        side(o.1)
        side(o.2)
        side(o.3)
        return best
    }

    /// Max over the 4 directions of `1 − center / min(side₁, side₂)`, clamped at 0 (float samples ≥ 0); -1 when the
    /// center or a side is negative (unknown).
    @inline(__always) static func contrast(
        _ px: UnsafeBufferPointer<Float>, _ i: Int, _ o: (Int, Int, Int, Int)
    ) -> Float {
        let c = px[i]
        guard c >= 0 else { return -1 }
        var best: Float = 0
        var unknown = false
        func side(_ off: Int) {
            let a = px[i + off]
            let b = px[i - off]
            if a < 0 || b < 0 {
                unknown = true
                return
            }
            let s = min(a, b)
            if s > c { best = max(best, 1 - c / s) }
        }
        side(o.0)
        side(o.1)
        side(o.2)
        side(o.3)
        return unknown ? -1 : best
    }
}
