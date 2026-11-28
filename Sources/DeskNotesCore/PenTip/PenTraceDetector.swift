import Foundation

/// Finds the pen tip by tracing the pen body in the image outward from the thumb/index pinch.
///
/// All geometry is in pixel space and every length threshold is relative to the hand's palm size, so the detector
/// is resolution-independent. Only a region of interest around the grip (≤ `roiRadius` × palm size) is sampled.
///
/// Steps:
/// 1. Grip point G = thumb-tip/index-tip midpoint; direction guess = wrist → G, pulled toward the prior tip.
/// 2. Coarse fan of rays from G (±60°, ±35° with a prior; 2° steps). Along each ray a perpendicular "bar"
///    response is sampled every 1.5 px at three side offsets (pen width need not be known): the color distance
///    between the pen-side samples and *both* outside samples (min of the two sides, so single edges and a shadow
///    along one side score low). A run of response must start near G; the pen is the ray whose run reaches
///    farthest while still pen-wide (rotated rays leave the pen early; look-alikes such as the desk strip
///    between a light pen and its converging shadow end short of the tip; an ink line continuing from the tip
///    adds no wide reach). Ties go to the stronger run.
/// 3. Fine angular refinement (0.5°), then a robust centerline fit (IRLS) from perpendicular profiles along the
///    run, which also measures the body width. Stations stop where the width collapses (an ink line).
/// 4. Tip along the fitted axis (`PenGeometry.locateTip`): the body end is where the structure stops being wide;
///    the tip is the sub-pixel half-contrast point of the final drop of the bar response just past it, with a
///    floor adapted to the desk texture beyond. A thin structure running on past any plausible nib is an ink line
///    leaving the tip, and the tip is placed just past the body end instead.
public struct PenTraceDetector {
    /// Creates a detector with the default tuning.
    public init() {}

    /// Traces the pen held by `hand`. `prior` (e.g. a predicted tip for this frame) narrows the search.
    /// Returns nil when no pen body is found; `handIndex` is left nil (the caller knows it).
    public func trace(_ frame: FrameInput, hand: HandObservation, prior: PenTipEstimate?) -> PenTipEstimate? {
        traceDetailed(frame, hand: hand, prior: prior)?.estimate
    }

    // MARK: - Tuning

    /// ROI radius around the grip, in palm sizes.
    static let roiRadius = 1.5
    /// A run must start within this distance of the grip, in palm sizes.
    static let runStartLimit = 0.4
    /// Minimum traced length, in palm sizes.
    static let minLength = 0.15
    /// Half-width of the coarse fan (radians) without a prior.
    static let fanHalfWidth = 60.0 * Double.pi / 180
    /// Half-width of the coarse fan (radians) around a prior.
    static let priorFanHalfWidth = 35.0 * Double.pi / 180
    /// Coarse sample step along rays, px.
    static let rayStep = 1.5
    /// Side offsets (px) of the bar response in the coarse fan.
    static let sideOffsets: [Double] = [3.5, 5.5, 8.5]
    /// Response below this never counts as pen (8-bit color distance units).
    static let responseFloor: Float = 9
    /// Per-sample cap so a few very strong samples do not dominate a run's score.
    static let responseCap: Float = 40
    /// Allowed gap (samples) inside a run.
    static let maxGapSamples = 3

    // MARK: - Implementation

    /// Full trace result with internals the composite detector uses.
    struct Result {
        var estimate: PenTipEstimate
        /// Grip → tip distance in px.
        var length: Double
        /// Estimated pen body width in px.
        var width: Double
    }

    func traceDetailed(_ frame: FrameInput, hand: HandObservation, prior: PenTipEstimate?) -> Result? {
        let size = frame.image.size
        guard let palm = HandMetrics.palmSize(hand, imageSize: size),
            let grip = PenGeometry.gripPoint(hand, imageSize: size)
        else { return nil }
        var guess = PenGeometry.directionGuess(hand, grip: grip, imageSize: size)
        var halfWidth = Self.fanHalfWidth
        if let prior {
            let toPrior = frame.toPixels(prior.position) - grip
            if toPrior.length > Self.minLength * palm && toPrior.length < Self.roiRadius * palm {
                guess = guess.map { ($0 + toPrior.normalized * 2).normalized } ?? toPrior.normalized
                halfWidth = Self.priorFanHalfWidth
            }
        }
        guard let guess else { return nil }
        return frame.image.pixels.withUnsafeBufferPointer { buffer -> Result? in
            guard let base = buffer.baseAddress else { return nil }
            let sampler = RGBSampler(base: base, width: frame.image.width, height: frame.image.height)
            return trace(sampler, frame: frame, grip: grip, guess: guess, halfWidth: halfWidth, palm: palm)
        }
    }

    private struct Run {
        var start = 0.0
        var end = 0.0
        var score = 0.0
        var meanResponse = 0.0
        var offset = 0.0
        /// Distance from the grip to where the run stops being pen-wide.
        var reach = 0.0

        /// The pen is the structure reaching farthest from the grip: rays rotated off the pen leave it early,
        /// while strong look-alikes (the desk strip between a light pen and its converging shadow) end short of
        /// the tip. Reach ties (within 2 px) go to the stronger, longer-scoring run.
        func isBetter(than other: Run) -> Bool {
            if abs(reach - other.reach) > 2 { return reach > other.reach }
            return score > other.score
        }
    }

    private func trace(
        _ sampler: RGBSampler, frame: FrameInput, grip: Vec2, guess: Vec2, halfWidth: Double, palm: Double
    ) -> Result? {
        let maxS = Self.roiRadius * palm
        let guessAngle = atan2(guess.y, guess.x)
        let coarseStep = 2.0 * Double.pi / 180
        let count = Int((halfWidth / coarseStep).rounded())
        var best: (angle: Double, run: Run)?
        var buffer = [Float](repeating: 0, count: Int(maxS / Self.rayStep) + 2)
        var offsets = [Int](repeating: 0, count: buffer.count)
        for k in -count...count {
            let delta = Double(k) * coarseStep
            let angle = guessAngle + delta
            guard
                var run = scanRay(
                    sampler, grip: grip, angle: angle, maxS: maxS, palm: palm, buffer: &buffer,
                    offsets: &offsets)
            else { continue }
            let t = delta / halfWidth
            run.score *= 1 - 0.15 * t * t
            if best == nil || run.isBetter(than: best!.run) { best = (angle, run) }
        }
        guard var best else { return nil }
        // Fine angular refinement.
        let fineStep = 0.5 * Double.pi / 180
        let center = best.angle
        for k in -4...4 where k != 0 {
            let angle = center + Double(k) * fineStep
            guard
                let run = scanRay(
                    sampler, grip: grip, angle: angle, maxS: maxS, palm: palm, buffer: &buffer,
                    offsets: &offsets)
            else { continue }
            if run.isBetter(than: best.run) { best = (angle, run) }
        }
        guard best.run.end - best.run.start >= Self.minLength * palm else { return nil }
        let dir = Vec2(cos(best.angle), sin(best.angle))
        var line = PenLine(origin: grip, direction: dir)
        var width = best.run.offset * 2 - 3
        if let fit = PenGeometry.fitCenterline(
            sampler, line: line, from: max(best.run.start, 0.1 * palm), to: best.run.end - 4,
            maxHalfWidth: max(best.run.offset + 2, 8))
        {
            line = fit.line
            width = fit.width
        }
        guard
            let end = PenGeometry.locateTip(
                sampler, line: line, interiorFrom: max(best.run.start, 0.1 * palm), approximateEnd: best.run.end,
                width: width)
        else { return nil }
        let tip = end.point
        let length = tip.distance(to: grip)
        guard length >= Self.minLength * palm, tip.x >= 0, tip.y >= 0, tip.x <= frame.image.size.x,
            tip.y <= frame.image.size.y
        else { return nil }
        let lengthFactor = min(1, (best.run.end - best.run.start) / (0.35 * palm))
        let contrastFactor = min(1, best.run.meanResponse / 30)
        let confidence = min(max(0.35 + 0.65 * lengthFactor * contrastFactor, 0), 1)
        let estimate = PenTipEstimate(
            position: frame.toNormalized(tip), confidence: confidence, source: .imageTrace,
            axis: (grip - tip).normalized)
        return Result(estimate: estimate, length: length, width: width)
    }

    /// Samples the bar response along one ray and returns its best run, or nil when it has none.
    private func scanRay(
        _ sampler: RGBSampler, grip: Vec2, angle: Double, maxS: Double, palm: Double, buffer: inout [Float],
        offsets: inout [Int]
    ) -> Run? {
        let dir = Vec2(cos(angle), sin(angle))
        let normal = dir.perpendicular
        let startLimit = Int(Self.runStartLimit * palm / Self.rayStep)
        var n = 0
        var s = 0.0
        var lastAbove = -1
        while s <= maxS && n < buffer.count {
            // Past the start limit, nothing more can be gained once no run is in progress.
            if n > startLimit && (lastAbove < 0 || n - lastAbove > Self.maxGapSamples) { break }
            let p = grip + dir * s
            guard sampler.contains(p, margin: 2) else { break }
            let c = sampler.sample(p)
            let r0 = barResponse(sampler, center: c, at: p, normal: normal, offset: Self.sideOffsets[0])
            let r1 = barResponse(sampler, center: c, at: p, normal: normal, offset: Self.sideOffsets[1])
            let r2 = barResponse(sampler, center: c, at: p, normal: normal, offset: Self.sideOffsets[2])
            let bestResponse = max(r0, r1, r2)
            // The narrowest offset that (nearly) explains the response: thin lines (ink) pick the smallest.
            let bestOffset = r0 >= 0.85 * bestResponse ? 0 : (r1 >= 0.85 * bestResponse ? 1 : 2)
            buffer[n] = bestResponse
            offsets[n] = bestOffset
            if bestResponse >= Self.responseFloor { lastAbove = n }
            n += 1
            s += Self.rayStep
        }
        var best: Run?
        var i = 0
        while i < n {
            guard buffer[i] >= Self.responseFloor else {
                i += 1
                continue
            }
            if i > startLimit { break }
            var j = i
            var last = i
            var lastWide = -1
            var gap = 0
            var score = 0.0
            var sum = 0.0
            var samples = 0
            var offsetVotes = [0, 0, 0]
            while j < n {
                if buffer[j] >= Self.responseFloor {
                    gap = 0
                    last = j
                    if offsets[j] > 0 { lastWide = j }
                    score += Double(min(buffer[j], Self.responseCap))
                    sum += Double(buffer[j])
                    samples += 1
                    offsetVotes[offsets[j]] += 1
                } else {
                    gap += 1
                    if gap > Self.maxGapSamples { break }
                }
                j += 1
            }
            let vote = offsetVotes.indices.max { offsetVotes[$0] < offsetVotes[$1] } ?? 0
            // Reach of a wide pen ends where it turns thin (an ink line running on from the tip adds no reach).
            let reachIndex = vote > 0 && lastWide >= 0 ? lastWide : last
            let run = Run(
                start: Double(i) * Self.rayStep, end: Double(last) * Self.rayStep, score: score * Self.rayStep,
                meanResponse: sum / Double(max(samples, 1)), offset: Self.sideOffsets[vote],
                reach: Double(reachIndex) * Self.rayStep)
            if best == nil || run.score > best!.score { best = run }
            i = j + 1
        }
        return best
    }
}

// MARK: - Shared geometry and sampling

/// A line in pixel space: `origin + direction * s` (direction is a unit vector pointing toward the tip).
struct PenLine {
    var origin: Vec2
    var direction: Vec2

    var normal: Vec2 { direction.perpendicular }
    func point(_ s: Double, lateral: Double = 0) -> Vec2 { origin + direction * s + normal * lateral }
}

/// Bilinear RGB sampling of a BGRA buffer (pixel centers at integer + 0.5, clamped at the border).
struct RGBSampler {
    let base: UnsafePointer<UInt8>
    let width: Int
    let height: Int

    @inline(__always) func contains(_ p: Vec2, margin: Double) -> Bool {
        p.x >= margin && p.y >= margin && p.x <= Double(width) - margin && p.y <= Double(height) - margin
    }

    @inline(__always) func pixel(_ x: Int, _ y: Int) -> SIMD3<Float> {
        let i = (y * width + x) * 4
        return SIMD3(Float(base[i + 2]), Float(base[i + 1]), Float(base[i]))
    }

    @inline(__always) func sample(_ p: Vec2) -> SIMD3<Float> {
        let fx = min(max(p.x - 0.5, 0), Double(width - 1))
        let fy = min(max(p.y - 0.5, 0), Double(height - 1))
        let x0 = Int(fx)
        let y0 = Int(fy)
        let x1 = min(x0 + 1, width - 1)
        let y1 = min(y0 + 1, height - 1)
        let tx = Float(fx - Double(x0))
        let ty = Float(fy - Double(y0))
        let a = pixel(x0, y0)
        let b = pixel(x1, y0)
        let c = pixel(x0, y1)
        let d = pixel(x1, y1)
        let top = a + (b - a) * tx
        let bottom = c + (d - c) * tx
        return top + (bottom - top) * ty
    }
}

/// Bar response at `p` across `normal`: how much the pen-side samples differ from *both* outside samples at
/// ±`offset` (min of the two sides, so a single edge or a shadow on one side scores low). Pen-side samples are
/// the center and, for wide offsets, the points 3 px inside each edge — so pens whose center matches the desk
/// (a white pen with a highlight on white paper) still respond through their shaded edges.
@inline(__always) func barResponse(
    _ sampler: RGBSampler, center c: SIMD3<Float>, at p: Vec2, normal n: Vec2, offset o: Double
) -> Float {
    let l = sampler.sample(p + n * o)
    let r = sampler.sample(p - n * o)
    var v = min(colorDistance(c, l), colorDistance(c, r))
    if o >= 5 {
        let il = sampler.sample(p + n * (o - 3))
        let ir = sampler.sample(p - n * (o - 3))
        v = max(v, min(colorDistance(il, l), colorDistance(ir, r)))
    }
    return v
}

/// Color distance in 8-bit units: RGB Euclidean distance / √3 (a pure luma step of Δ gives Δ).
@inline(__always) func colorDistance(_ a: SIMD3<Float>, _ b: SIMD3<Float>) -> Float {
    let d = a - b
    return ((d * d).sum() / 3).squareRoot()
}

enum PenGeometry {
    /// Thumb-tip / index-tip midpoint in pixel space (either one alone when the other is missing).
    static func gripPoint(_ hand: HandObservation, imageSize: Vec2) -> Vec2? {
        let thumb = HandMetrics.pixel(.thumbTip, hand, imageSize)
        let index = HandMetrics.pixel(.indexTip, hand, imageSize)
        switch (thumb, index) {
        case (let t?, let i?): return (t + i) / 2
        case (let t?, nil): return t
        case (nil, let i?): return i
        default: return nil
        }
    }

    /// Initial grip → tip direction: wrist → grip, else index MCP → grip.
    static func directionGuess(_ hand: HandObservation, grip: Vec2, imageSize: Vec2) -> Vec2? {
        for joint in [HandJoint.wrist, .indexMCP, .middleMCP] {
            if let p = HandMetrics.pixel(joint, hand, imageSize), p.distance(to: grip) > 1e-6 {
                return (grip - p).normalized
            }
        }
        return nil
    }

    /// Robust centerline fit from perpendicular profiles at stations along `line` between `from` and `to`.
    /// Each profile's pen edges are its half-contrast crossings between the center color and each side's own
    /// background, so a shadow on one side does not shift the center much. Returns the refit line (same
    /// orientation, origin moved onto the centerline) and the median width.
    static func fitCenterline(
        _ sampler: RGBSampler, line: PenLine, from: Double, to: Double, maxHalfWidth: Double
    ) -> (line: PenLine, width: Double)? {
        guard to - from > 6 else { return nil }
        let reach = Double(Int(min(maxHalfWidth + 4, 16)))
        let lateralCount = Int(reach) * 2 + 1
        let sideOffset = Int((maxHalfWidth - 2).rounded())
        var profile = [SIMD3<Float>](repeating: .zero, count: lateralCount)
        var measured: [(s: Double, center: Double, width: Double, weight: Double)?] = []
        let stationStep = max(2.0, (to - from) / 32)
        var s = from
        while s <= to {
            for j in 0..<lateralCount {
                profile[j] = sampler.sample(line.point(s, lateral: Double(j) - reach))
            }
            let m = measureProfile(profile, mid: Int(reach), offset: sideOffset)
            measured.append(m.map { (s, $0.center - reach, $0.width, $0.contrast) })
            s += stationStep
        }
        // Keep the body: stations from the grip side until the width collapses (e.g. onto an ink line that
        // continues from the tip), using the upper-quartile width of the first half as the reference.
        let firstHalf = measured.prefix(max(1, measured.count / 2)).compactMap { $0?.width }.sorted()
        guard !firstHalf.isEmpty else { return nil }
        let reference = firstHalf[min(firstHalf.count - 1, firstHalf.count * 3 / 4)]
        var stations: [(s: Double, center: Double, width: Double, weight: Double)] = []
        var narrow = 0
        for m in measured {
            if let m, m.width >= 0.6 * reference {
                stations.append(m)
                narrow = 0
            } else {
                narrow += 1
                if narrow >= 3 && !stations.isEmpty { break }
            }
        }
        guard stations.count >= 3 else { return nil }
        // Iteratively reweighted least squares of lateral = a + b * s.
        var weights = stations.map { min($0.weight, 20) }
        var a = 0.0
        var b = 0.0
        for _ in 0..<4 {
            var sw = 0.0
            var ss = 0.0
            var sl = 0.0
            var sss = 0.0
            var ssl = 0.0
            for (st, w) in zip(stations, weights) {
                sw += w
                ss += w * st.s
                sl += w * st.center
                sss += w * st.s * st.s
                ssl += w * st.s * st.center
            }
            let det = sw * sss - ss * ss
            guard sw > 0, abs(det) > 1e-9 else { return nil }
            b = (sw * ssl - ss * sl) / det
            a = (sl - b * ss) / sw
            for i in stations.indices {
                let r = abs(stations[i].center - (a + b * stations[i].s))
                weights[i] = min(stations[i].weight, 20) / (1 + (r / 1.0) * (r / 1.0))
            }
        }
        // The fit refines the fan direction; a large turn means it locked onto something else.
        guard abs(b) < 0.2 else { return nil }
        let p0 = line.point(0, lateral: a)
        let p1 = line.point(100, lateral: a + 100 * b)
        let widths = stations.map(\.width).sorted()
        return (PenLine(origin: p0, direction: (p1 - p0).normalized), widths[widths.count / 2])
    }

    /// Center (index units) and width of the bar around `mid` in a perpendicular color profile.
    private static func measureProfile(_ profile: [SIMD3<Float>], mid approximateMid: Int, offset o: Int) -> (
        center: Double, width: Double, contrast: Double
    )? {
        let n = profile.count
        // The bar center: the lateral position with the strongest bar response (the ray need not be centered).
        guard n > 2 * o + 2 else { return nil }
        var mid = approximateMid
        var bestScore: Float = -1
        let lower = max(o, approximateMid - 3)
        let upper = min(n - o - 1, approximateMid + 3)
        guard lower <= upper else { return nil }
        for j in lower...upper {
            var v = min(colorDistance(profile[j], profile[j - o]), colorDistance(profile[j], profile[j + o]))
            if o >= 5 {
                v = max(
                    v,
                    min(
                        colorDistance(profile[j - o + 3], profile[j - o]),
                        colorDistance(profile[j + o - 3], profile[j + o])))
            }
            if v > bestScore {
                bestScore = v
                mid = j
            }
        }
        mid = min(max(mid, 1), n - 2)
        let pen = (profile[mid - 1] + profile[mid] + profile[mid + 1]) / 3
        func edge(_ step: Int) -> (position: Double, contrast: Float)? {
            // Side background: the sample farthest (in color) from the pen among the outer half of the side.
            var bgDistance: Float = 0
            var j = mid + step
            while j >= 0 && j < n {
                bgDistance = max(bgDistance, colorDistance(profile[j], pen))
                j += step
            }
            guard bgDistance >= PenTraceDetector.responseFloor else { return nil }
            let half = bgDistance / 2
            var prev = colorDistance(profile[mid], pen)
            j = mid + step
            while j >= 0 && j < n {
                let d = colorDistance(profile[j], pen)
                if d >= half {
                    let t = Double((half - prev) / max(d - prev, 1e-3))
                    return (Double(j - step) + Double(step) * t, bgDistance)
                }
                prev = d
                j += step
            }
            return nil
        }
        guard let left = edge(-1), let right = edge(1) else { return nil }
        let width = right.position - left.position
        guard width > 1.5 else { return nil }
        return ((left.position + right.position) / 2, width, Double(min(left.contrast, right.contrast)))
    }

    /// Locates the tip along `line` (distances along the line, px) for a pen of body `width`, starting in the pen
    /// interior at `interiorFrom`, with the bar ending near `approximateEnd`.
    ///
    /// 1. Body end: the last sustained station where the samples well inside both body edges still differ from the
    ///    outside about as much as the pen does (a *wide* structure). Thin structures past it — the tapering nib,
    ///    but also an ink line leaving the tip — do not count. A side much weaker than the other (the pen's own
    ///    shadow alongside it) is ignored.
    /// 2. The tip is the sub-pixel half-contrast point of the final drop of the bar response just past the body end
    ///    (within `maxNibFraction` × grip distance, at least 6 px). `nibFrom` (just past a color marker band) makes
    ///    the nib's own contrast, not the band's, set the "still pen" level.
    /// 3. When the width test held along the body and the thin structure runs on farther than any plausible nib
    ///    (> max(4.5 px, 0.55 × width)), it is an ink line continuing from the tip (ink and nib apex look alike),
    ///    and the tip is placed just past the body end.
    static func locateTip(
        _ sampler: RGBSampler, line: PenLine, interiorFrom: Double, approximateEnd: Double, width: Double,
        maxNibFraction: Double = 0.12, nibFrom: Double? = nil
    ) -> (point: Vec2, distance: Double, contrast: Double)? {
        let step = 0.5
        let lo = max(interiorFrom, 0)
        let hi = approximateEnd + 24
        let count = Int((hi - lo) / step) + 1
        guard count > 8 else { return nil }
        let w = max(width, 3)
        let offset = min(max(w / 2 + 2.5, 3.5), 11)
        let inner = 0.6 * w / 2
        let widthInformative = inner >= 1.9
        let reach = Int((w / 2 + 3).rounded(.up))
        let lats: [Double] = [-1.5, -0.75, 0, 0.75, 1.5]
        var response = [Float](repeating: 0, count: count)
        var wideness = [Float](repeating: 0, count: count)
        var bestLat = [Double](repeating: 0, count: count)
        var valid = count
        let n = line.normal
        for i in 0..<count {
            let s = lo + Double(i) * step
            guard sampler.contains(line.point(s), margin: max(offset, Double(reach)) + 3) else {
                valid = i
                break
            }
            var best: Float = 0
            var bestScore: Float = -1
            var lat = 0.0
            for l in lats {
                let q = line.point(s, lateral: l)
                let v = barResponse(sampler, center: sampler.sample(q), at: q, normal: n, offset: offset)
                // Prefer the fitted centerline: wide pens have a flat response plateau across small shifts.
                let score = v * (1 - 0.08 * Float(abs(l)))
                if score > bestScore {
                    bestScore = score
                    best = v
                    lat = l
                }
            }
            response[i] = best
            bestLat[i] = lat
        }
        guard valid > 8 else { return nil }
        // Response floor from the desk texture beyond the bar (low-contrast pens need a low floor).
        let aheadStart = Int((approximateEnd + 6 - lo) / step)
        var floor = PenTraceDetector.responseFloor
        if aheadStart + 6 <= valid {
            let ahead = Array(response[aheadStart..<valid]).sorted()
            floor = min(max(2.5 * ahead[ahead.count / 2], 6), PenTraceDetector.responseFloor + 3)
        }
        // Wideness: do the samples well inside the body edges still differ from outside, as much as the pen does?
        let edge = offset - 3
        for i in 0..<valid where response[i] >= floor {
            guard widthInformative else {
                wideness[i] = 1
                continue
            }
            let q = line.point(lo + Double(i) * step, lateral: bestLat[i])
            let c = sampler.sample(q)
            // Per side: (inner-or-edge contrast, pen contrast) against that side's outside sample. A side whose
            // pen contrast is much weaker than the other's (e.g. the pen's own shadow beside it) is ignored.
            func side(_ sign: Double) -> (value: Float, reference: Float) {
                let out = sampler.sample(q + n * (offset * sign))
                let atEdge = edge >= 2 ? colorDistance(sampler.sample(q + n * (edge * sign)), out) : 0
                let atInner = colorDistance(sampler.sample(q + n * (inner * sign)), out)
                return (max(atInner, atEdge), max(colorDistance(c, out), atEdge))
            }
            let left = side(1)
            let right = side(-1)
            let minReference = max(floor, 0.4 * max(left.reference, right.reference))
            var ratio: Float = 2
            if left.reference >= minReference { ratio = min(ratio, left.value / left.reference) }
            if right.reference >= minReference { ratio = min(ratio, right.value / right.reference) }
            wideness[i] = ratio > 1.5 ? 0 : min(ratio, 1)
        }
        // 1. Body end (wideness box-smoothed over ±2 px).
        var wide = [Bool](repeating: false, count: valid)
        var acc: Float = 0
        let half = 4
        for i in 0..<min(valid, half) { acc += wideness[i] }
        for i in 0..<valid {
            if i + half < valid { acc += wideness[i + half] }
            if i - half - 1 >= 0 { acc -= wideness[i - half - 1] }
            let n = min(valid - 1, i + half) - max(0, i - half) + 1
            wide[i] = acc / Float(n) >= 0.5 && response[i] >= floor
        }
        // The last sustained (≥ 2 px) wide segment inside the continuous bar response.
        var bodyEnd = -1
        var gap = 0
        var segment = 0
        for i in 0..<valid {
            if response[i] >= floor {
                gap = 0
            } else {
                gap += 1
                if gap > 24 { break }
            }
            if wide[i] {
                segment += 1
                // A short wide segment right after the body (e.g. a dark nib's base behind a light body's color
                // transition) still counts; an isolated one farther out needs 2 px.
                let nearBody = bodyEnd >= 0 && i - bodyEnd <= 12
                if segment >= 4 || (nearBody && segment >= 2) { bodyEnd = i }
            } else {
                segment = 0
            }
        }
        guard bodyEnd >= 0 else { return nil }
        let bodyEndS = lo + Double(bodyEnd) * step
        // 2. End of the bar response just past the body: the nib (or an ink line continuing from it).
        let nibMax = max(6, maxNibFraction * bodyEndS)
        let first = max(0, bodyEnd - 4)
        let searchEnd = min(valid - 1, bodyEnd + Int((nibMax + 10) / step))
        // The level of "still pen" comes from past the body end (a dark nib behind a light body, or just past a
        // color marker band at `nibFrom`, has its own, often much weaker, contrast).
        let levelStart = max(first, min(searchEnd, nibFrom.map { Int(($0 - lo) / step) } ?? (bodyEnd + 1)))
        var peak: Float = 0
        for i in levelStart...max(levelStart, min(searchEnd, bodyEnd + Int(nibMax / step))) {
            peak = max(peak, response[i])
        }
        let threshold = max(floor * 1.2, 0.3 * peak)
        var last = -1
        gap = 0
        for i in first...searchEnd {
            if response[i] >= threshold {
                last = i
                gap = 0
            } else if last >= 0 {
                gap += 1
                if gap > 4 { break }
            }
        }
        guard last >= 0 else { return nil }
        // Half-contrast crossing of the final drop, relative to the level just behind it.
        var top = last
        var k = max(levelStart, last - 6)
        while k <= last {
            if response[k] > response[top] { top = k }
            k += 1
        }
        let halfLevel = response[top] / 2
        var tipIndex = Double(last)
        k = top
        while k + 1 < valid {
            if response[k + 1] < halfLevel {
                let t = Double((response[k] - halfLevel) / max(response[k] - response[k + 1], 1e-3))
                tipIndex = Double(k) + min(max(t, 0), 1)
                break
            }
            k += 1
        }
        // 3. Ink line continuing from the tip — only when the width test held along most of the body.
        var bodyStations = 0
        var wideStations = 0
        for i in 0...bodyEnd where response[i] >= floor {
            bodyStations += 1
            if wide[i] { wideStations += 1 }
        }
        let widthReliable = wideStations * 10 >= bodyStations * 6
        if nibFrom == nil && widthReliable && lo + tipIndex * step - bodyEndS > max(4.5, 0.55 * w) {
            tipIndex = Double(bodyEnd) + min(max(0.2 * w, 1), 3) / step
        }
        let s = lo + tipIndex * step
        let latIndex = max(0, min(valid - 1, Int(tipIndex) - 1))
        return (line.point(s, lateral: bestLat[latIndex]), s, Double(response[latIndex]))
    }
}
