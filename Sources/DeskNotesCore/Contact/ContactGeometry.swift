import Foundation

/// Integer pixel rectangle `[x0, x1) × [y0, y1)` in analysis-image pixel space.
struct PixelRect: Equatable, Sendable {
    var x0 = 0
    var y0 = 0
    var x1 = 0
    var y1 = 0

    var width: Int { max(0, x1 - x0) }
    var height: Int { max(0, y1 - y0) }
    var isEmpty: Bool { width == 0 || height == 0 }

    /// Box around `points` grown by `margin` pixels and clipped to a `width × height` image.
    static func around(_ points: [Vec2], margin: Double, width: Int, height: Int) -> PixelRect {
        guard let first = points.first else { return PixelRect() }
        var lo = first
        var hi = first
        for p in points.dropFirst() {
            lo = Vec2(min(lo.x, p.x), min(lo.y, p.y))
            hi = Vec2(max(hi.x, p.x), max(hi.y, p.y))
        }
        func clampInt(_ v: Double, _ limit: Int) -> Int {
            guard v.isFinite else { return 0 }
            return min(max(Int(v.rounded(.down)), 0), limit)
        }
        return PixelRect(
            x0: clampInt(lo.x - margin, width), y0: clampInt(lo.y - margin, height),
            x1: clampInt(hi.x + margin + 1, width), y1: clampInt(hi.y + margin + 1, height))
    }
}

/// Per-frame ROI bit mask (one byte per pixel) of regions that are not plain desk.
///
/// Bits: `body` = pen or hand covers the pixel (desk not observable), `penShadow` = predicted pen-shadow strip,
/// `trail` = keep-out around recent tip positions (frozen in the background model until checked for ink).
/// Pixels outside the ROI read as `body` (unknown = not observable).
struct RegionMask: Sendable {
    static let body: UInt8 = 1
    static let penShadow: UInt8 = 2
    static let trail: UInt8 = 4
    /// Thin dark line (ink): much darker than both sides along some direction. Shadows are too wide and too faint.
    static let ink: UInt8 = 8
    /// Pixels that passed the thin-dark test themselves (`ink` also covers their 4-neighbours).
    static let inkCore: UInt8 = 16

    private(set) var rect = PixelRect()
    private(set) var bits: [UInt8] = []

    /// Clears the mask and resizes it to `rect` (reuses storage).
    mutating func reset(to rect: PixelRect) {
        self.rect = rect
        bits.resize(to: rect.width * rect.height, fill: 0)
        bits.withUnsafeMutableBufferPointer { $0.update(repeating: 0) }
    }

    /// Bits at a pixel-space point (`body` outside the ROI).
    @inline(__always) func value(at p: Vec2) -> UInt8 {
        guard p.x.isFinite, p.y.isFinite else { return Self.body }
        let x = Int(p.x.rounded(.down)) - rect.x0
        let y = Int(p.y.rounded(.down)) - rect.y0
        guard x >= 0, y >= 0, x < rect.width, y < rect.height else { return Self.body }
        return bits[y * rect.width + x]
    }

    /// ORs `bit` into every pixel whose center lies within the tapered capsule `a`(radius `ra`) → `b`(`rb`).
    mutating func fillCapsule(_ a: Vec2, _ b: Vec2, ra: Double, rb: Double, bit: UInt8) {
        let reach = max(ra, rb) + 1
        let box = PixelRect.around([a, b], margin: reach, width: Int.max / 4, height: Int.max / 4)
        let x0 = max(box.x0, rect.x0)
        let y0 = max(box.y0, rect.y0)
        let x1 = min(box.x1, rect.x1)
        let y1 = min(box.y1, rect.y1)
        guard x0 < x1, y0 < y1, a.x.isFinite, a.y.isFinite, b.x.isFinite, b.y.isFinite else { return }
        let d = b - a
        let len2 = d.lengthSquared
        let inv = len2 > 1e-12 ? 1 / len2 : 0
        let w = rect.width
        let rx0 = rect.x0
        let ry0 = rect.y0
        // Per row, only the pixels near the part of the segment within reach of the row are tested: a pixel inside
        // the capsule lies within its radius (≤ `reach` − 1) of its closest segment point, so that point's y is within
        // reach of the row and the pixel's x within reach of that point's x (the 1 px of slack covers rounding). The
        // test itself is unchanged, so exactly the same pixels are set.
        let span = reach + 1
        bits.withUnsafeMutableBufferPointer { buf in
            for y in y0..<y1 {
                let py = Double(y) + 0.5 - a.y
                var t0 = 0.0
                var t1 = 1.0
                if abs(d.y) > 1e-9 {
                    let ta = (py - span) / d.y
                    let tb = (py + span) / d.y
                    t0 = max(min(ta, tb), 0)
                    t1 = min(max(ta, tb), 1)
                    if t0 > t1 { continue }
                } else if abs(py) > span {
                    continue
                }
                let xa = a.x + d.x * t0
                let xb = a.x + d.x * t1
                let lo = Int(min(max((min(xa, xb) - span - 1).rounded(.down), Double(x0)), Double(x1)))
                let hi = Int(min(max((max(xa, xb) + span + 1).rounded(.up), Double(x0)), Double(x1)))
                guard lo < hi else { continue }
                for x in lo..<hi {
                    let px = Double(x) + 0.5 - a.x
                    var t = (px * d.x + py * d.y) * inv
                    t = t < 0 ? 0 : (t > 1 ? 1 : t)
                    let ex = px - d.x * t
                    let ey = py - d.y * t
                    let r = ra + (rb - ra) * t
                    if ex * ex + ey * ey <= r * r { buf[(y - ry0) * w + (x - rx0)] |= bit }
                }
            }
        }
    }

    /// ORs `bit` into pixels inside the convex polygon `points` grown by `margin` pixels.
    mutating func fillConvexPolygon(_ points: [Vec2], margin: Double, bit: UInt8) {
        guard points.count >= 3 else { return }
        let hull = Self.convexHull(points)
        guard hull.count >= 3 else { return }
        let box = PixelRect.around(hull, margin: margin + 1, width: Int.max / 4, height: Int.max / 4)
        let x0 = max(box.x0, rect.x0)
        let y0 = max(box.y0, rect.y0)
        let x1 = min(box.x1, rect.x1)
        let y1 = min(box.y1, rect.y1)
        guard x0 < x1, y0 < y1 else { return }
        // Edge half-planes with outward normals.
        var edges: [(p: Vec2, n: Vec2)] = []
        for i in hull.indices {
            let p = hull[i]
            let q = hull[(i + 1) % hull.count]
            let e = (q - p).normalized
            edges.append((p, Vec2(e.y, -e.x)))
        }
        let centroid = hull.reduce(Vec2.zero, +) / Double(hull.count)
        // Orient normals outward.
        for i in edges.indices where (centroid - edges[i].p).dot(edges[i].n) > 0 { edges[i].n = -edges[i].n }
        let w = rect.width
        let rx0 = rect.x0
        let ry0 = rect.y0
        bits.withUnsafeMutableBufferPointer { buf in
            for y in y0..<y1 {
                for x in x0..<x1 {
                    let c = Vec2(Double(x) + 0.5, Double(y) + 0.5)
                    var inside = true
                    for e in edges where (c - e.p).dot(e.n) > margin {
                        inside = false
                        break
                    }
                    if inside { buf[(y - ry0) * w + (x - rx0)] |= bit }
                }
            }
        }
    }

    /// ORs `ink` into pixels of `roi` (same rect) that are darker by at least `contrast` (relative) than both
    /// neighbours `distance` pixels away along the horizontal, vertical or a diagonal direction.
    mutating func markThinDark(_ roi: SmoothedROI, distance: Int, contrast: Float) {
        guard roi.rect == rect, rect.width > 2 * distance, rect.height > 2 * distance else { return }
        let w = rect.width
        let h = rect.height
        let k = distance
        let keep = 1 - contrast
        roi.values.withUnsafeBufferPointer { v in
            bits.withUnsafeMutableBufferPointer { out in
                // Straight-line per pixel (every neighbour loaded, the tests combined as bit masks, wrapping index
                // arithmetic on indices that stay inside the ROI) so the loops vectorize; the same pixels are marked.
                @inline(__always) func below(_ c: Float, _ a: Float) -> UInt8 { c < a ? 1 : 0 }
                let kw = k &* w
                for y in k..<(h - k) {
                    let row = y &* w
                    for x in k..<(w - k) {
                        let i = row &+ x
                        let c = v[i] / keep
                        let horizontal = below(c, v[i &- k]) & below(c, v[i &+ k])
                        let vertical = below(c, v[i &- kw]) & below(c, v[i &+ kw])
                        let diagonal = below(c, v[i &- kw &- k]) & below(c, v[i &+ kw &+ k])
                        let antiDiagonal = below(c, v[i &- kw &+ k]) & below(c, v[i &+ kw &- k])
                        out[i] |= (horizontal | vertical | diagonal | antiDiagonal) &* Self.ink
                    }
                }
                // Grow by one pixel: the blurred edges of a line are dark too but fail the both-sides test.
                for y in 1..<(h - 1) {
                    let row = y &* w
                    for x in 1..<(w - 1) {
                        let i = row &+ x
                        out[i] |= out[i] & Self.ink != 0 ? Self.inkCore : 0
                    }
                }
                for y in 1..<(h - 1) {
                    for x in 1..<(w - 1) {
                        let i = y * w + x
                        guard out[i] & Self.inkCore != 0 else { continue }
                        out[i - 1] |= Self.ink
                        out[i + 1] |= Self.ink
                        out[i - w] |= Self.ink
                        out[i + w] |= Self.ink
                    }
                }
            }
        }
    }

    /// Andrew's monotone chain convex hull.
    static func convexHull(_ points: [Vec2]) -> [Vec2] {
        let pts = points.filter { $0.x.isFinite && $0.y.isFinite }.sorted {
            $0.x < $1.x || ($0.x == $1.x && $0.y < $1.y)
        }
        guard pts.count >= 3 else { return pts }
        var lower: [Vec2] = []
        for p in pts {
            while lower.count >= 2,
                (lower[lower.count - 1] - lower[lower.count - 2]).cross(p - lower[lower.count - 2]) <= 0
            {
                lower.removeLast()
            }
            lower.append(p)
        }
        var upper: [Vec2] = []
        for p in pts.reversed() {
            while upper.count >= 2,
                (upper[upper.count - 1] - upper[upper.count - 2]).cross(p - upper[upper.count - 2]) <= 0
            {
                upper.removeLast()
            }
            upper.append(p)
        }
        return Array(lower.dropLast() + upper.dropLast())
    }
}

extension Array {
    /// Resizes to `count` elements in place, keeping the storage (the ROI changes size every frame: reallocating and
    /// zero-filling up to a few MB per frame costs page faults). Kept elements keep their values, new ones are `fill`.
    mutating func resize(to count: Int, fill: Element) {
        if count < self.count {
            removeLast(self.count - count)
        } else if count > self.count {
            append(contentsOf: repeatElement(fill, count: count - self.count))
        }
    }
}

/// Box-filtered (3×3) luma over an ROI, as floats, for low-noise sub-pixel sampling.
struct SmoothedROI: Sendable {
    var rect = PixelRect()
    var values: [Float] = []
    private var rowSums: [Float] = []

    /// Recomputes the 3×3 box mean of `luma` over `rect` (edges clamped to the image).
    mutating func compute(_ luma: LumaImage, rect: PixelRect) {
        self.rect = rect
        let w = rect.width
        let h = rect.height
        let count = w * h
        values.resize(to: count, fill: 0)
        // Horizontal sums over rows y0-1 ... y1 (clamped), stored for h + 2 rows.
        let rows = h + 2
        rowSums.resize(to: rows * w, fill: 0)
        let iw = luma.width
        let ih = luma.height
        guard count > 0 else { return }
        // Wrapping index arithmetic (every index lies inside the image / the ROI buffers) so the loops vectorize.
        let x0 = rect.x0
        luma.pixels.withUnsafeBufferPointer { src in
            rowSums.withUnsafeMutableBufferPointer { rs in
                for r in 0..<rows {
                    let y = min(max(rect.y0 &+ r &- 1, 0), ih &- 1)
                    let row = y &* iw
                    let out = r &* w
                    for i in 0..<w {
                        let x = x0 &+ i
                        let xl = max(x &- 1, 0)
                        let xr = min(x &+ 1, iw &- 1)
                        rs[out &+ i] = Float(src[row &+ xl]) + Float(src[row &+ x]) + Float(src[row &+ xr])
                    }
                }
            }
        }
        rowSums.withUnsafeBufferPointer { rs in
            values.withUnsafeMutableBufferPointer { out in
                let ninth: Float = 1.0 / 9.0
                for r in 0..<h {
                    let a = r &* w
                    let b = a &+ w
                    let c = b &+ w
                    for i in 0..<w {
                        out[a &+ i] = (rs[a &+ i] + rs[b &+ i] + rs[c &+ i]) * ninth
                    }
                }
            }
        }
    }

    /// Bilinear sample at a pixel-space point (pixel centers at integer + 0.5); nil outside the ROI.
    @inline(__always) func sample(_ p: Vec2) -> Float? {
        let fx = p.x - 0.5 - Double(rect.x0)
        let fy = p.y - 0.5 - Double(rect.y0)
        guard fx >= 0, fy >= 0, fx < Double(rect.width - 1), fy < Double(rect.height - 1) else { return nil }
        let ix = Int(fx)
        let iy = Int(fy)
        let tx = Float(fx - Double(ix))
        let ty = Float(fy - Double(iy))
        let w = rect.width
        let i = iy * w + ix
        let a = values[i]
        let b = values[i + 1]
        let c = values[i + w]
        let d = values[i + w + 1]
        return (a + (b - a) * tx) + ((c + (d - c) * tx) - (a + (b - a) * tx)) * ty
    }

    /// Value at an ROI-local pixel index (no bounds check beyond the array's).
    @inline(__always) func value(x: Int, y: Int) -> Float? {
        let lx = x - rect.x0
        let ly = y - rect.y0
        guard lx >= 0, ly >= 0, lx < rect.width, ly < rect.height else { return nil }
        return values[ly * rect.width + lx]
    }
}

/// Pixel-space pen geometry the contact signals work with.
struct PenObservation: Sendable, Equatable {
    /// Tip, pixel space.
    var tip: Vec2
    /// Unit direction from the tip toward the grip, pixel space.
    var axis: Vec2
    /// Tip → grip distance in pixels.
    var length: Double
    /// Pen body half-width in pixels.
    var radius: Double
    /// Length of the conical nib in pixels (radius tapers to ~1 px at the tip).
    var coneLength: Double

    /// Unit normal (counter-clockwise perpendicular of `axis`).
    var normal: Vec2 { axis.perpendicular }

    /// Half-width of the pen body at distance `s` from the tip along the axis.
    func halfWidth(at s: Double) -> Double {
        let apex = min(1.2, radius)
        guard s < coneLength else { return radius }
        return apex + (radius - apex) * max(s, 0) / max(coneLength, 1e-6)
    }
}

/// Locates the pen body edges in the image to refine the perpendicular offset, direction and width of the pen
/// around a (noisy) tip estimate.
///
/// Matched filter on perpendicular color profiles at several stations between the nib and the grip: the pen body
/// is bounded by two opposite-signed edges `2·radius` apart. Each RGB channel is scored sign-agnostically and the
/// channel scores are summed, so pens of any color (even ones with the desk's luma) are found. The along-axis tip
/// position is left unchanged.
enum PenLineRefiner {
    /// Stations along the pen (fractions of tip → grip length) used for the edge profiles.
    static let stations: [Double] = [0.2, 0.29, 0.38, 0.47, 0.56, 0.65]

    /// Returns the refined pen and an edge-strength quality (mean channel step at the two edges, 8-bit units).
    /// `radiusPrior` is the expected half-width (pixels; default `pen.radius`); the search spans 2.5…8.5 % of palm.
    static func refine(
        _ pen: PenObservation, image: BGRAImage, palm: Double, radiusPrior: Double? = nil
    ) -> (pen: PenObservation, quality: Double) {
        let n = pen.normal
        let rMin = max(2.0, 0.025 * palm)
        let rMax = max(rMin + 0.5, 0.085 * palm)
        let maxShift = max(4.0, 0.035 * palm)
        let reach = Int((rMax + maxShift + 0.06 * pen.length + 3).rounded(.up))
        let count = 2 * reach + 1
        let channels = 3
        var grad = [Double](repeating: 0, count: channels * stations.count * count)
        let sMid = pen.length * 0.425
        var profile = [Double](repeating: 0, count: channels * count)
        for (k, f) in stations.enumerated() {
            let base = pen.tip + pen.axis * (pen.length * f)
            for i in 0..<count {
                let c = sampleRGB(image, base + n * Double(i - reach))
                profile[i] = c.0
                profile[count + i] = c.1
                profile[2 * count + i] = c.2
            }
            for ch in 0..<channels {
                let row = (ch * stations.count + k) * count
                for i in 1..<(count - 1) {
                    grad[row + i] = (profile[ch * count + i + 1] - profile[ch * count + i - 1]) * 0.5
                }
            }
        }
        // Best (offset, tilt) per radius, then the radius maximizing score × a log-normal prior around the expected
        // pen half-width (white-on-white pens show one strong edge only; the prior keeps the width plausible).
        var radii: [Double] = []
        var r0 = rMin
        while r0 <= rMax + 1e-9 {
            radii.append(r0)
            r0 += 0.5
        }
        var perRadius = [(score: Double, o: Double, beta: Double)](repeating: (0, 0, 0), count: radii.count)
        let betas: [Double] = [-0.06, -0.04, -0.02, 0, 0.02, 0.04, 0.06]
        let stationCount = stations.count
        let offsets = stations.map { pen.length * $0 - sMid }
        let reachD = Double(reach)
        let upper = Double(count - 2)
        let channelStride = stationCount * count
        // Station centers of one (offset, tilt) pair; scratch reused across pairs.
        var centers = [Double](repeating: 0, count: stationCount)
        grad.withUnsafeBufferPointer { gp in
            // Linear interpolation of the three channels' gradients at station `k`, profile offset `t` (all three
            // share the interpolation position, so it is computed once). Each channel's value is exactly the
            // per-channel interpolation `gp[i] * (1 - u) + gp[i + 1] * u` (0 outside the profile).
            @inline(__always) func g3(_ k: Int, _ t: Double) -> SIMD3<Double> {
                let f = t + reachD
                guard f >= 1, f < upper else { return .zero }
                let i = Int(f)
                let u = f - Double(i)
                let v = 1 - u
                let row = k * count + i
                let r1 = row + channelStride
                let r2 = r1 + channelStride
                return SIMD3(
                    gp[row] * v + gp[row + 1] * u, gp[r1] * v + gp[r1 + 1] * u, gp[r2] * v + gp[r2 + 1] * u)
            }
            var o = -maxShift
            while o <= maxShift + 1e-9 {
                for beta in betas {
                    for k in 0..<stationCount { centers[k] = o + beta * offsets[k] }
                    for ri in 0..<radii.count {
                        let r = radii[ri]
                        // Per channel, the same sum over the stations in the same order as one channel at a time.
                        var sum = SIMD3<Double>.zero
                        for k in 0..<stationCount {
                            let c = centers[k]
                            sum += g3(k, c - r) - g3(k, c + r)
                        }
                        var score = 0.0
                        score += abs(sum.x)
                        score += abs(sum.y)
                        score += abs(sum.z)
                        if score > perRadius[ri].score { perRadius[ri] = (score, o, beta) }
                    }
                }
                o += 0.5
            }
        }
        let expected = radiusPrior ?? pen.radius
        var best = (score: 0.0, o: 0.0, beta: 0.0, r: pen.radius)
        var bestWeighted = -1.0
        for (ri, r) in radii.enumerated() {
            let l = log(r / max(expected, 0.5)) / 0.3
            let weighted = perRadius[ri].score * exp(-0.5 * l * l)
            if weighted > bestWeighted {
                bestWeighted = weighted
                best = (perRadius[ri].score, perRadius[ri].o, perRadius[ri].beta, r)
            }
        }
        let quality = best.score / Double(stations.count) / 2
        guard quality > 4 else { return (pen, quality) }
        var out = pen
        out.tip = pen.tip + n * (best.o - best.beta * sMid)
        out.axis = (pen.axis + n * best.beta).normalized
        out.radius = best.r
        return (out, quality)
    }

    /// Along-axis tip refinement: where does the pen body really begin?
    ///
    /// A tip detector can slide along the axis — onto the dark strip of the shadow continuing past the nib while the
    /// pen hovers, or back onto the body. The body color is taken from the middle of the pen (`0.25…0.5` of the tip →
    /// grip length) and the desk from both flanks there. Walking the center line from 24 px ahead of the estimate,
    /// the body starts at the first run of 4 stations that match the body color across its full width and are not a
    /// multiplicative darkening of the desk (a shadow keeps the desk's chroma: equal per-channel current/desk ratios).
    /// The tip is put one nib-cone length before that (less for a nib of the body's color), and only moved back
    /// toward the grip, by at least `minAxialShift`. `continuesPastTip` reports a dark, shadow-like strip on the center line
    /// just beyond the refined tip.
    static func refineAlongAxis(_ pen: PenObservation, image: BGRAImage) -> (
        pen: PenObservation, shift: Double, confident: Bool, continuesPastTip: Bool, implausible: Bool
    ) {
        let a = pen.axis
        let n = pen.normal
        func rgb(_ p: Vec2) -> SIMD3<Double> {
            let c = sampleRGB(image, p)
            return SIMD3(c.0, c.1, c.2)
        }
        func length3(_ v: SIMD3<Double>) -> Double { (v * v).sum().squareRoot() }
        var body = SIMD3<Double>(repeating: 0)
        var desk = SIMD3<Double>(repeating: 0)
        let refStations = [0.25, 0.32, 0.39, 0.46].map { pen.length * $0 }
        for s in refStations {
            let q = pen.tip + a * s
            body += rgb(q) + rgb(q + n * (0.35 * pen.radius)) + rgb(q - n * (0.35 * pen.radius))
            let f1 = rgb(q + n * (pen.radius + 6))
            let f2 = rgb(q - n * (pen.radius + 6))
            // The brighter flank: the other one may be in the pen's shadow.
            desk += f1.sum() >= f2.sum() ? f1 : f2
        }
        body /= Double(refStations.count * 3)
        desk /= Double(refStations.count)
        let contrast = length3(body - desk)
        let maxShift = 24
        guard contrast >= 25, pen.length > 20 else { return (pen, 0, false, false, false) }
        // Ratio spread (max - min) / mean of current/desk per channel: ≈ 0 for a shadow or plain desk.
        func spread(_ c: SIMD3<Double>, _ ref: SIMD3<Double>) -> Double {
            let r = c / SIMD3(max(ref.x, 8), max(ref.y, 8), max(ref.z, 8))
            let mean = r.sum() / 3
            return (r.max() - r.min()) / max(mean, 0.05)
        }
        let bodySpread = spread(body, desk)
        func isBody(_ s: Double) -> Bool {
            let q = pen.tip + a * s
            let c = rgb(q)
            guard length3(c - body) <= 0.5 * contrast else { return false }
            // Full body width (a 3 px ink line on the center line is not the pen).
            let side = n * (0.5 * pen.radius)
            guard length3(rgb(q + side) - body) <= 0.5 * contrast, length3(rgb(q - side) - body) <= 0.5 * contrast
            else { return false }
            // A neutral-colored pen on a neutral desk cannot be told from a shadow by chroma; magnitude decides then.
            if bodySpread >= 0.15 {
                let localDesk =
                    rgb(q + n * (pen.radius + 6)).sum() >= rgb(q - n * (pen.radius + 6)).sum()
                    ? rgb(q + n * (pen.radius + 6)) : rgb(q - n * (pen.radius + 6))
                if spread(c, localDesk) < 0.4 * bodySpread { return false }
            }
            return true
        }
        let cone = pen.coneLength
        var start: Int?
        var s = -maxShift
        while s <= maxShift {
            let base = Double(s) + cone
            if isBody(base), isBody(base + 1.5), isBody(base + 3), isBody(base + 4.5) {
                start = s
                break
            }
            s += 1
        }
        // No pen body anywhere near the estimate although the pen is clearly visible: the estimate is off the pen.
        guard let shiftInt = start else { return (pen, 0, false, false, true) }
        // The run starts where the full body width begins. With a distinct (dark) nib that is one cone length past the
        // tip; a nib of the body's own color already reaches half the body width ~40 % into the cone.
        let nibMatchesBody = length3(rgb(pen.tip + a * (Double(shiftInt) + 0.5 * cone)) - body) <= 0.5 * contrast
        var shift = Double(shiftInt) + (nibMatchesBody ? 0.6 * cone : 0)
        // Small corrections are within the refinement's own noise; only a clear slide past the pen's end (onto the
        // shadow or desk ahead of it) is corrected. Moving the tip further out is never done: what lies ahead of a
        // pen-colored run is usually ink or shadow, not more pen.
        if shift < Self.minAxialShift { shift = 0 }
        // Far behind the estimate: not a small slide but a tip on something else (shadow tip, ink, desk).
        if shift > Self.maxAxialShift { return (pen, shift, true, false, true) }
        var out = pen
        out.tip = pen.tip + a * shift
        // Dark, shadow-like strip continuing past the refined tip on the center line.
        var dark = 0
        var probes = 0
        for t in stride(from: 3.0, through: 12.0, by: 1.5) {
            let q = out.tip - a * t
            let c = rgb(q)
            let f1 = rgb(q + n * (pen.radius + 6))
            let f2 = rgb(q - n * (pen.radius + 6))
            let localDesk = f1.sum() >= f2.sum() ? f1 : f2
            probes += 1
            if c.sum() < 0.9 * localDesk.sum(), spread(c, localDesk) < 0.15 { dark += 1 }
        }
        return (out, shift, true, dark * 10 >= probes * 6, false)
    }

    /// Smallest along-axis correction (pixels) applied by `refineAlongAxis`.
    static let minAxialShift = 5.0
    /// Largest along-axis correction (pixels); beyond it the estimate is reported implausible.
    static let maxAxialShift = 12.0

    /// Bilinear (r, g, b) at a pixel-space point (pixel centers at integer + 0.5), clamped to the border.
    static func sampleRGB(_ image: BGRAImage, _ p: Vec2) -> (Double, Double, Double) {
        let fx = min(max(p.x - 0.5, 0), Double(image.width - 1))
        let fy = min(max(p.y - 0.5, 0), Double(image.height - 1))
        let x0 = Int(fx)
        let y0 = Int(fy)
        let x1 = min(x0 + 1, image.width - 1)
        let y1 = min(y0 + 1, image.height - 1)
        let tx = fx - Double(x0)
        let ty = fy - Double(y0)
        let w00 = (1 - tx) * (1 - ty)
        let w10 = tx * (1 - ty)
        let w01 = (1 - tx) * ty
        let w11 = tx * ty
        let i00 = (y0 * image.width + x0) * 4
        let i10 = (y0 * image.width + x1) * 4
        let i01 = (y1 * image.width + x0) * 4
        let i11 = (y1 * image.width + x1) * 4
        let px = image.pixels
        func ch(_ o: Int) -> Double {
            Double(px[i00 + o]) * w00 + Double(px[i10 + o]) * w10 + Double(px[i01 + o]) * w01 + Double(px[i11 + o])
                * w11
        }
        return (ch(2), ch(1), ch(0))
    }
}
