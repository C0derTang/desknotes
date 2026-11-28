import Foundation

/// Stateless polyline post-processing helpers for ink strokes.
public enum StrokeSmoothing {
    /// Ramer–Douglas–Peucker simplification with tolerance in the points' own units.
    public static func simplify(_ pts: [Vec2], tolerance: Double) -> [Vec2] {
        let n = pts.count
        guard n > 2 else { return pts }
        var keep = [Bool](repeating: false, count: n)
        keep[0] = true
        keep[n - 1] = true
        var stack: [(Int, Int)] = [(0, n - 1)]
        while let (lo, hi) = stack.popLast() {
            guard hi > lo + 1 else { continue }
            var maxD = -1.0
            var idx = lo
            for i in (lo + 1)..<hi {
                let d = segmentDistance(pts[i], pts[lo], pts[hi])
                if d > maxD {
                    maxD = d
                    idx = i
                }
            }
            if maxD > tolerance {
                keep[idx] = true
                stack.append((lo, idx))
                stack.append((idx, hi))
            }
        }
        return zip(pts, keep).filter { $0.1 }.map { $0.0 }
    }

    /// Centripetal Catmull–Rom resampling: returns a dense smooth polyline through the input points,
    /// with `samplesPerSegment` points per input segment (endpoints preserved).
    public static func catmullRom(_ pts: [Vec2], samplesPerSegment: Int) -> [Vec2] {
        var p: [Vec2] = []
        for q in pts where p.last != q { p.append(q) }
        guard p.count > 2, samplesPerSegment > 1 else { return p }
        let n = p.count
        var out: [Vec2] = []
        out.reserveCapacity((n - 1) * samplesPerSegment + 1)
        for i in 0..<(n - 1) {
            let p1 = p[i]
            let p2 = p[i + 1]
            let p0 = i > 0 ? p[i - 1] : 2 * p1 - p2
            let p3 = i + 2 < n ? p[i + 2] : 2 * p2 - p1
            let t0 = 0.0
            let t1 = t0 + knotStep(p0, p1)
            let t2 = t1 + knotStep(p1, p2)
            let t3 = t2 + knotStep(p2, p3)
            for s in 0..<samplesPerSegment {
                let t = t1 + (t2 - t1) * Double(s) / Double(samplesPerSegment)
                let a1 = Vec2.lerp(p0, p1, (t - t0) / (t1 - t0))
                let a2 = Vec2.lerp(p1, p2, (t - t1) / (t2 - t1))
                let a3 = Vec2.lerp(p2, p3, (t - t2) / (t3 - t2))
                let b1 = Vec2.lerp(a1, a2, (t - t0) / (t2 - t0))
                let b2 = Vec2.lerp(a2, a3, (t - t1) / (t3 - t1))
                out.append(s == 0 ? p1 : Vec2.lerp(b1, b2, (t - t1) / (t2 - t1)))
            }
        }
        out.append(p[n - 1])
        return out
    }

    /// Uniform arc-length resampling at `spacing`.
    public static func resample(_ pts: [Vec2], spacing: Double) -> [Vec2] {
        guard pts.count > 1, spacing > 0 else { return pts }
        var out = [pts[0]]
        var last = pts[0]
        for i in 1..<pts.count {
            var a = pts[i - 1]
            let b = pts[i]
            while true {
                let remaining = last.distance(to: b)
                if remaining < spacing { break }
                // Intersect the circle of radius `spacing` around `last` with segment a-b.
                let d = b - a
                let f = a - last
                let qa = d.lengthSquared
                guard qa > 1e-18 else { break }
                let qb = 2 * f.dot(d)
                let qc = f.lengthSquared - spacing * spacing
                let disc = max(qb * qb - 4 * qa * qc, 0).squareRoot()
                let u = min(max((-qb + disc) / (2 * qa), 0), 1)
                let next = a + d * u
                out.append(next)
                last = next
                a = next
            }
        }
        if let end = pts.last, out.last != end { out.append(end) }
        return out
    }

    /// Drop points closer than `minDistance` to the previously kept point (keeps first and last).
    public static func dedupe(_ pts: [Vec2], minDistance: Double) -> [Vec2] {
        guard pts.count > 2 else { return pts }
        var out = [pts[0]]
        for i in 1..<(pts.count - 1) where pts[i].distance(to: out[out.count - 1]) >= minDistance {
            out.append(pts[i])
        }
        out.append(pts[pts.count - 1])
        return out
    }

    private static func knotStep(_ a: Vec2, _ b: Vec2) -> Double {
        max(a.distance(to: b).squareRoot(), 1e-6)
    }

    private static func segmentDistance(_ p: Vec2, _ a: Vec2, _ b: Vec2) -> Double {
        let ab = b - a
        let l2 = ab.lengthSquared
        guard l2 > 1e-18 else { return p.distance(to: a) }
        let t = min(max((p - a).dot(ab) / l2, 0), 1)
        return p.distance(to: a + ab * t)
    }
}
