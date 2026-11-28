import Foundation

/// A 2D projective transform (3x3 homography) acting on `Vec2` points.
public struct Homography: Sendable, Equatable, Codable {
    /// Row-major 3x3, normalized so m[8] == 1 when possible.
    public var m: [Double]

    /// The identity transform.
    public static let identity = Homography(m: [1, 0, 0, 0, 1, 0, 0, 0, 1])

    init(m: [Double]) {
        var m = m
        if m.count == 9, abs(m[8]) > 1e-12, m[8] != 1 {
            let s = 1 / m[8]
            for i in 0..<9 { m[i] *= s }
            m[8] = 1
        }
        self.m = m
    }

    /// DLT solve from exactly 4 correspondences (no three collinear). Returns nil if degenerate.
    public init?(from src: [Vec2], to dst: [Vec2]) {
        guard src.count == 4, dst.count == 4 else { return nil }
        guard Homography.noThreeCollinear(src), Homography.noThreeCollinear(dst) else { return nil }
        for p in src + dst where !(p.x.isFinite && p.y.isFinite) { return nil }

        var a = [[Double]](repeating: [Double](repeating: 0, count: 9), count: 8)
        for i in 0..<4 {
            let (x, y) = (src[i].x, src[i].y)
            let (u, v) = (dst[i].x, dst[i].y)
            a[2 * i] = [x, y, 1, 0, 0, 0, -u * x, -u * y, u]
            a[2 * i + 1] = [0, 0, 0, x, y, 1, -v * x, -v * y, v]
        }
        guard let h = Homography.solve(&a) else { return nil }
        self.init(m: h + [1])
    }

    /// Applies the transform to a point (projective divide included).
    public func apply(_ p: Vec2) -> Vec2 {
        let x = m[0] * p.x + m[1] * p.y + m[2]
        let y = m[3] * p.x + m[4] * p.y + m[5]
        let w = m[6] * p.x + m[7] * p.y + m[8]
        return Vec2(x / w, y / w)
    }

    /// The inverse transform, or nil when the matrix is singular.
    public var inverse: Homography? {
        let a = m[0], b = m[1], c = m[2], d = m[3], e = m[4], f = m[5], g = m[6], h = m[7], i = m[8]
        let det = a * (e * i - f * h) - b * (d * i - f * g) + c * (d * h - e * g)
        let scale = m.map { abs($0) }.max() ?? 0
        guard det.isFinite, abs(det) > 1e-14 * scale * scale * scale else { return nil }
        let adj = [
            e * i - f * h, c * h - b * i, b * f - c * e,
            f * g - d * i, a * i - c * g, c * d - a * f,
            d * h - e * g, b * g - a * h, a * e - b * d,
        ]
        return Homography(m: adj.map { $0 / det })
    }

    /// self ∘ other: apply `other` first, then `self`.
    public func concatenated(with other: Homography) -> Homography {
        var r = [Double](repeating: 0, count: 9)
        for row in 0..<3 {
            for col in 0..<3 {
                var s = 0.0
                for k in 0..<3 { s += m[row * 3 + k] * other.m[k * 3 + col] }
                r[row * 3 + col] = s
            }
        }
        return Homography(m: r)
    }

    private static func noThreeCollinear(_ p: [Vec2]) -> Bool {
        let xs = p.map { $0.x }, ys = p.map { $0.y }
        let extent = max((xs.max()! - xs.min()!), (ys.max()! - ys.min()!))
        guard extent > 0 else { return false }
        let eps = 1e-9 * extent * extent
        for i in 0..<4 {
            for j in (i + 1)..<4 {
                for k in (j + 1)..<4 where abs((p[j] - p[i]).cross(p[k] - p[i])) <= eps {
                    return false
                }
            }
        }
        return true
    }

    /// Gaussian elimination with partial pivoting on an 8x9 augmented matrix.
    private static func solve(_ a: inout [[Double]]) -> [Double]? {
        let n = 8
        for col in 0..<n {
            var pivot = col
            for r in (col + 1)..<n where abs(a[r][col]) > abs(a[pivot][col]) { pivot = r }
            guard abs(a[pivot][col]) > 1e-12 else { return nil }
            a.swapAt(col, pivot)
            for r in (col + 1)..<n {
                let f = a[r][col] / a[col][col]
                if f == 0 { continue }
                for c in col...n { a[r][c] -= f * a[col][c] }
            }
        }
        var x = [Double](repeating: 0, count: n)
        for r in stride(from: n - 1, through: 0, by: -1) {
            var s = a[r][n]
            for c in (r + 1)..<n { s -= a[r][c] * x[c] }
            x[r] = s / a[r][r]
        }
        return x.allSatisfy { $0.isFinite } ? x : nil
    }
}
