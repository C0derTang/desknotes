import Foundation

extension InkCapture {
    /// Image-space (pixel) shapes that hide the page on one frame: the hands (grown joint hulls), the nib (a disc) and
    /// the pen body (a capsule from the tip to past the grip).
    struct Occluders {
        struct Capsule {
            var a: Vec2
            var b: Vec2
            var radius: Double
        }

        struct Polygon {
            /// Edge points with outward unit normals.
            var edges: [(p: Vec2, n: Vec2)]
            var margin: Double
            var lo: Vec2
            var hi: Vec2
        }

        var capsules: [Capsule] = []
        var polygons: [Polygon] = []

        init() {}

        /// The occluders of `frame`; `penTip`, `grip` in pixel space, `axis`/`length` the last seen pen axis (tip →
        /// grip) for a pen whose grip is not known; the nib and pen widen by `spread` (an uncertain tip).
        init(
            _ frame: FrameInput, palm: Double, penTip: Vec2?, grip: Vec2?, axis: Vec2?, length: Double?,
            spread: Double = 1, configuration c: Configuration
        ) {
            let size = frame.image.size
            let margin = c.handMargin * palm
            for hand in frame.hands {
                let pts = HandJoint.allCases.compactMap { hand.point($0) }.map { $0 * size }
                let hull = RegionMask.convexHull(pts)
                guard hull.count >= 3 else {
                    for p in pts { capsules.append(Capsule(a: p, b: p, radius: 2 * margin)) }
                    continue
                }
                let centroid = hull.reduce(Vec2.zero, +) / Double(hull.count)
                var edges: [(p: Vec2, n: Vec2)] = []
                var lo = hull[0]
                var hi = hull[0]
                for i in hull.indices {
                    let p = hull[i]
                    let e = (hull[(i + 1) % hull.count] - p).normalized
                    var n = Vec2(e.y, -e.x)
                    if (centroid - p).dot(n) > 0 { n = -n }
                    edges.append((p, n))
                    lo = Vec2(min(lo.x, p.x), min(lo.y, p.y))
                    hi = Vec2(max(hi.x, p.x), max(hi.y, p.y))
                }
                let grow = Vec2(margin, margin)
                polygons.append(Polygon(edges: edges, margin: margin, lo: lo - grow, hi: hi + grow))
            }
            guard let tip = penTip else { return }
            capsules.append(Capsule(a: tip, b: tip, radius: max(c.tipExclusion * spread * palm, c.minTipExclusion)))
            let body = c.penRadius * spread * palm
            if let grip, grip.distance(to: tip) > 1 {
                capsules.append(Capsule(a: tip, b: grip + (grip - tip) * c.penTail, radius: body))
            } else if let axis, let length {
                capsules.append(Capsule(a: tip, b: tip + axis * (length * (1 + c.penTail)), radius: body))
            }
        }

        var isEmpty: Bool { capsules.isEmpty && polygons.isEmpty }

        /// The same shapes grown by `g` pixels.
        func grown(by g: Double) -> Occluders {
            var out = Occluders()
            out.capsules = capsules.map { Capsule(a: $0.a, b: $0.b, radius: $0.radius + g) }
            out.polygons = polygons.map {
                Polygon(edges: $0.edges, margin: $0.margin + g, lo: $0.lo - Vec2(g, g), hi: $0.hi + Vec2(g, g))
            }
            return out
        }

        /// The shapes that may touch the pixel-space box `lo`–`hi`.
        func near(_ lo: Vec2, _ hi: Vec2) -> Occluders {
            var out = Occluders()
            for c in capsules {
                let r = Vec2(c.radius, c.radius)
                let cl = Vec2(min(c.a.x, c.b.x), min(c.a.y, c.b.y)) - r
                let ch = Vec2(max(c.a.x, c.b.x), max(c.a.y, c.b.y)) + r
                if cl.x <= hi.x, ch.x >= lo.x, cl.y <= hi.y, ch.y >= lo.y { out.capsules.append(c) }
            }
            for p in polygons where p.lo.x <= hi.x && p.hi.x >= lo.x && p.lo.y <= hi.y && p.hi.y >= lo.y {
                out.polygons.append(p)
            }
            return out
        }

        /// Whether pixel-space point `q` is hidden.
        @inline(__always) func covers(_ q: Vec2) -> Bool {
            for c in capsules {
                let ab = c.b - c.a
                let l2 = ab.lengthSquared
                let t = l2 > 1e-12 ? min(max((q - c.a).dot(ab) / l2, 0), 1) : 0
                if (q - (c.a + ab * t)).lengthSquared <= c.radius * c.radius { return true }
            }
            for p in polygons {
                guard q.x >= p.lo.x, q.x <= p.hi.x, q.y >= p.lo.y, q.y <= p.hi.y else { continue }
                var inside = true
                for e in p.edges where (q - e.p).dot(e.n) > p.margin {
                    inside = false
                    break
                }
                if inside { return true }
            }
            return false
        }
    }
}
