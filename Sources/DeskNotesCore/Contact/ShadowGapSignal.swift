import Foundation

/// One frame's shadow measurement.
struct ShadowReading: Sendable, Equatable {
    /// Distance from the pen tip to the tip of its cast shadow, pixels (0 = touching).
    var gapPixels: Double = 0
    /// `gapPixels` / palm size.
    var gapNormalized: Double = 0
    /// Relative darkness of the best-fitting shadow strip vs its flanks (≈ shadow strength when visible).
    var contrast: Double = 0
    /// Typical contrast of a wrong hypothesis (noise floor of the fit).
    var noiseFloor: Double = 0
    /// How much the measurement can be trusted, 0...1 (0 = no shadow visible / light unknown).
    var confidence: Double = 0
    /// Learned shadow direction (radians, pixel space, atan2(y, x)).
    var lightAngle: Double = 0
    /// Learned shadow divergence along the pen (shadow offset growth per pixel of pen length).
    var slope: Double = 0
    /// Confidence in the learned light direction, 0...1.
    var lightConfidence: Double = 0
    /// 0...1: how well the shadow can be seen beside the pen given the light direction (0 = under the pen).
    var observability: Double = 0
    /// Best fit among contact hypotheses (gap ≤ 1 px).
    var contactScore: Double = 0
    /// Best fit among clearly-lifted hypotheses (gap ≥ `ShadowGapSignal.hoverSplit` × palm).
    var hoverScore: Double = 0
}

/// Tip-to-shadow gap.
///
/// Physics: every point of the pen at height `h` casts its shadow displaced by `d · k · h` along the light's
/// shadow direction `d`. The grip end is higher than the tip (the pen is tilted), so the shadow of the pen at
/// distance `s` from the tip is offset by `δ(s) = δ₀ + c · s`, and `δ₀` (the tip–shadow gap) → 0 at contact: the
/// shadow converges into the nib. A lifted pen's shadow detaches from the tip along `d`.
///
/// The signal fits this strip model to the 3×3-smoothed ROI — edge pairs just inside vs. just outside both strip
/// edges plus the center vs. the flanks, ignoring pixels covered by the pen, the hand or thin ink lines — over the
/// near half of the pen (the grip end is usually under the hand or its shadow). `d` and `c` are lamp/pen properties
/// that change slowly, so they are learned online: a global all-direction search runs until the light is confident
/// (and every few frames after), a local refinement otherwise, and the light is only learned from frames whose apex is
/// clearly displaced (at contact the strip direction `a + c·d` cannot separate `d` from `c`). The gap is read from a
/// 1D profile at the learned light (far less noisy than a free fit) unless the free fit explains the image clearly
/// better. Shadow directions close to the pen axis are skipped and reported as unobservable (the shadow hides under
/// the pen), and confidence drops to 0 without a visible shadow (no contrast above the fit's noise floor).
struct ShadowGapSignal: Sendable {
    /// Frames between global (all-direction) searches once the light is learned.
    static let globalInterval = 6

    private(set) var lightAngle: Double?
    private(set) var slope = 0.4
    private(set) var lightConfidence = 0.0
    private(set) var noiseFloor = 0.03
    private var framesSinceGlobal = Int.max / 2

    /// Forgets the learned light.
    mutating func reset() { self = ShadowGapSignal() }

    /// Shadow divergence values searched (shadow offset growth per pixel of pen length).
    static let slopes = [0.15, 0.3, 0.45, 0.65, 0.9, 1.25]

    /// Gap (fraction of palm size) from which a hypothesis counts as clearly lifted.
    static let hoverSplit = 0.035

    /// Largest gap searched, pixels.
    static func maxGap(palm: Double) -> Double { max(12, 0.26 * palm) }

    /// Measures the gap for `pen` on the smoothed ROI (`mask` marks pen/hand pixels as `RegionMask.body`).
    /// `contactBias` (pixels) is the gap the estimator typically reads at confirmed contact; it shifts the
    /// contact / clearly-lifted hypothesis classes.
    mutating func measure(
        _ roi: SmoothedROI, mask: RegionMask, pen: PenObservation, palm: Double, contactBias: Double = 0
    ) -> ShadowReading {
        let scorer = StripScorer(roi: roi, mask: mask, pen: pen, stationStep: max(2.5, pen.length / 30))
        let maxGap = Self.maxGap(palm: palm)
        framesSinceGlobal += 1

        var best = (score: -Double.infinity, theta: 0.0, c: slope, delta: 0.0)
        func consider(_ theta: Double, _ c: Double, _ delta: Double, _ s: StripScorer) {
            guard Self.observable(theta, pen) else { return }
            let r = s.score(theta: theta, slope: c, gap: delta)
            if r.score > best.score { best = (r.score, theta, c, delta) }
        }
        let global = lightAngle == nil || lightConfidence < 0.5 || framesSinceGlobal >= Self.globalInterval
        if global {
            framesSinceGlobal = 0
            var all: [Double] = []
            all.reserveCapacity(24 * Self.slopes.count * 24)
            // Best hypothesis per direction, then refine the three best directions.
            var perTheta = [(score: Double, c: Double)](repeating: (-Double.infinity, slope), count: 24)
            for i in 0..<24 {
                let theta = Double(i) * Double.pi / 12
                guard Self.observable(theta, pen) else { continue }
                for c in Self.slopes {
                    var delta = 0.0
                    while delta <= maxGap {
                        let r = scorer.score(theta: theta, slope: c, gap: delta)
                        all.append(r.score)
                        if r.score > perTheta[i].score { perTheta[i] = (r.score, c) }
                        delta += 3
                    }
                }
            }
            all.sort()
            let median = all.isEmpty ? 0 : all[all.count / 2]
            let p90 = all.isEmpty ? 0 : all[all.count * 9 / 10]
            noiseFloor += 0.2 * (max(median, p90 * 0.5) - noiseFloor)
            let top = perTheta.indices.sorted { perTheta[$0].score > perTheta[$1].score }.prefix(3)
            for i in top where perTheta[i].score.isFinite {
                let t0 = Double(i) * Double.pi / 12
                for dt in [-0.13, -0.065, 0, 0.065, 0.13] {
                    for f in [0.8, 1, 1.25] {
                        var delta = 0.0
                        while delta <= maxGap {
                            consider(t0 + dt, perTheta[i].c * f, delta, scorer)
                            delta += 1.5
                        }
                    }
                }
            }
        } else if let theta0 = lightAngle {
            for dt in [-0.1, -0.05, 0, 0.05, 0.1] {
                for f in [0.88, 1, 1.12] {
                    var delta = 0.0
                    while delta <= maxGap {
                        consider(theta0 + dt, slope * f, delta, scorer)
                        delta += 1.5
                    }
                }
            }
        }
        // Gap profile at the learned light, unless the free fit explains the image clearly better.
        func profile(_ theta: Double, _ c: Double) -> (values: [Double], peak: Int) {
            let steps = Int(maxGap.rounded(.down))
            var values = [Double](repeating: 0, count: steps + 1)
            var k = 0
            for i in 0...steps {
                values[i] = scorer.score(theta: theta, slope: c, gap: Double(i)).score
                if values[i] > values[k] { k = i }
            }
            return (values, k)
        }
        var refTheta = best.theta
        var refSlope = best.c
        var prof = profile(refTheta, refSlope)
        let hoverGap = Self.hoverGap(palm: palm)
        if let learned = lightAngle, lightConfidence >= 0.3 {
            let fixed = profile(learned, slope)
            let fixedPeak = fixed.values[fixed.peak]
            let explainsImage = fixedPeak >= prof.values[prof.peak] - 0.03
            // The light is only identifiable while the shadow apex is displaced from the tip: at contact the
            // visible strip leaves the pen along a + c·d, which many (d, c) pairs explain. Learn from frames the
            // learned light itself reads as hovering, or (slowly) unlearn when it fails to explain the image.
            if Double(fixed.peak) >= hoverGap || !explainsImage, best.delta >= hoverGap {
                learn(theta: best.theta, c: best.c, score: best.score, global: global)
            }
            if explainsImage {
                prof = fixed
                refTheta = learned
                refSlope = slope
            }
        } else if best.delta >= hoverGap {
            learn(theta: best.theta, c: best.c, score: best.score, global: global)
        }
        let profile = prof.values
        let steps = profile.count - 1
        let k = prof.peak
        var gap = Double(k)
        if k > 0, k < steps {
            let a = profile[k - 1]
            let b = profile[k]
            let c = profile[k + 1]
            let denom = a - 2 * b + c
            if denom < -1e-9 { gap += min(max(0.5 * (a - c) / denom, -0.5), 0.5) }
        }
        let contrast = profile[k]
        var reading = ShadowReading()
        let contactEnd = min(steps, Int((contactBias + 1).rounded(.down)))
        let split = min(steps, max(contactEnd + 1, Int((contactBias + Self.hoverSplit * palm).rounded(.up))))
        reading.contactScore = profile[0...contactEnd].max() ?? 0
        reading.hoverScore = split <= steps ? (profile[split...].max() ?? 0) : 0
        reading.gapPixels = gap
        reading.gapNormalized = gap / max(palm, 1)
        reading.contrast = contrast
        reading.noiseFloor = noiseFloor
        reading.lightAngle = refTheta
        reading.slope = refSlope
        reading.lightConfidence = lightConfidence
        let lift = contrast - max(noiseFloor, 0.01)
        // Observability: with the shadow running along the pen axis it hides under the pen body and slides along it.
        let d = Vec2(cos(refTheta), sin(refTheta))
        let offAxis = abs(d.cross(pen.axis))
        reading.observability = min(max((offAxis - 0.35) / 0.25, 0), 1)
        reading.confidence = lightConfidence * reading.observability * min(max((lift - 0.02) / 0.05, 0), 1)
        return reading
    }

    /// Weight in 0...1 of a fit with relative darkness `score` above the noise floor.
    private func contrastWeight(_ score: Double) -> Double {
        min(max((score - max(noiseFloor, 0.01) - 0.025) / 0.06, 0), 1)
    }

    /// Re-fits the shadow divergence on a frame whose contact is confirmed independently (new ink behind a tip
    /// that is down): at contact the visible strip leaves the tip along `a + c·d`, so with the light direction fixed
    /// this pins `c`, and errors in the learned direction are absorbed instead of biasing the gap.
    mutating func calibrateAtContact(_ roi: SmoothedROI, mask: RegionMask, pen: PenObservation) {
        guard let theta = lightAngle, lightConfidence >= 0.3, Self.observable(theta, pen) else { return }
        let scorer = StripScorer(roi: roi, mask: mask, pen: pen, stationStep: max(2.5, pen.length / 30))
        var best = (score: -Double.infinity, c: slope)
        for f in [0.65, 0.75, 0.85, 0.93, 1, 1.08, 1.18, 1.33, 1.5] {
            for gap in [0.0, 1.0] {
                let r = scorer.score(theta: theta, slope: slope * f, gap: gap)
                if r.score > best.score { best = (r.score, slope * f) }
            }
        }
        let w = contrastWeight(best.score)
        slope += 0.25 * w * (best.c - slope)
    }

    /// Lowers trust in the learned light (called when independent evidence contradicts the shadow reading); once
    /// trust is gone the light is forgotten and relearned by the global search.
    mutating func distrustLight() {
        lightConfidence *= 0.5
        if lightConfidence < 0.15 {
            lightAngle = nil
            lightConfidence = 0
            framesSinceGlobal = Int.max / 2
        }
    }

    /// Minimum apex displacement (pixels) for a fit to say anything about the light direction.
    static func hoverGap(palm: Double) -> Double { max(5, 0.035 * palm) }

    private mutating func learn(theta: Double, c: Double, score: Double, global: Bool) {
        let w = contrastWeight(score)
        guard w > 0 else { return }
        guard let current = lightAngle else {
            lightAngle = theta
            slope = c
            lightConfidence = 0.3 * w
            return
        }
        let diff = Self.wrap(theta - current)
        let rate = global ? 0.3 : 0.15
        if abs(diff) < 0.35 {
            lightAngle = current + rate * w * diff
            slope += rate * w * (c - slope)
            if global { lightConfidence += 0.25 * w * (1 - lightConfidence) }
        } else if global {
            lightConfidence -= 0.12 * w * lightConfidence
            if lightConfidence < 0.15 {
                lightAngle = theta
                slope = c
                lightConfidence = 0.3 * w
            }
        }
    }

    /// Shadow directions within ~17° of the pen axis are not searched: the shadow then hides under the pen and the
    /// strip model degenerates (it would fit any dark blob near the tip).
    static func observable(_ theta: Double, _ pen: PenObservation) -> Bool {
        abs(Vec2(cos(theta), sin(theta)).cross(pen.axis)) >= 0.3
    }

    /// Wraps an angle difference to (-π, π].
    static func wrap(_ a: Double) -> Double {
        var x = a.truncatingRemainder(dividingBy: 2 * Double.pi)
        if x > Double.pi { x -= 2 * Double.pi }
        if x <= -Double.pi { x += 2 * Double.pi }
        return x
    }
}

/// Scores pen-shadow strip hypotheses on the smoothed ROI.
struct StripScorer {
    let roi: SmoothedROI
    let mask: RegionMask
    let pen: PenObservation
    /// Distances from the tip along the pen at which the strip is probed.
    let stations: [Double]
    /// Fraction of the tip → grip length probed (the grip end is often under the hand or its shadow).
    static let reach = 0.5
    let widths: [Double]

    init(roi: SmoothedROI, mask: RegionMask, pen: PenObservation, stationStep: Double) {
        self.roi = roi
        self.mask = mask
        self.pen = pen
        var s: [Double] = []
        var x = 0.0
        let end = StripScorer.reach * pen.length
        while x <= end {
            s.append(x)
            x += stationStep
        }
        stations = s
        widths = s.map { pen.halfWidth(at: $0) }
    }

    /// Mean relative darkness of the strip vs its flanks over observable stations, shrunk toward 0 when few
    /// stations are observable.
    func score(theta: Double, slope c: Double, gap delta: Double) -> (score: Double, visible: Int) {
        let dx = cos(theta)
        let dy = sin(theta)
        let u = (pen.axis + Vec2(dx, dy) * c).normalized
        let mx = -u.y
        let my = u.x
        let ax = pen.axis.x
        let ay = pen.axis.y
        let tx = pen.tip.x
        let ty = pen.tip.y
        let rect = roi.rect
        let rw = rect.width
        let rh = rect.height
        let ox = Double(rect.x0)
        let oy = Double(rect.y0)
        let blocking = RegionMask.body | RegionMask.ink
        let limitX = Double(rw - 1)
        let limitY = Double(rh - 1)
        return roi.values.withUnsafeBufferPointer { values in
            mask.bits.withUnsafeBufferPointer { bits in
                // Bilinear sample of the smoothed ROI at a pixel-space point; NaN when masked or outside.
                // The integer parts are taken without trapping conversions: past the range guard every coordinate is
                // finite and non-negative (truncation is the floor) and below the ROI size.
                @inline(__always) func probe(_ px: Double, _ py: Double) -> Float {
                    let fx = px - 0.5 - ox
                    let fy = py - 0.5 - oy
                    guard fx >= 0, fy >= 0, fx < limitX, fy < limitY else { return .nan }
                    let mxi = floorIndex(px - ox)
                    let myi = floorIndex(py - oy)
                    guard mxi < rw, myi < rh, bits[myi &* rw &+ mxi] & blocking == 0 else { return .nan }
                    let flx = fx.rounded(.down)
                    let fly = fy.rounded(.down)
                    let ix = floorIndex(flx)
                    let iy = floorIndex(fly)
                    let wx = Float(fx - flx)
                    let wy = Float(fy - fly)
                    let i = iy &* rw &+ ix
                    let top = values[i] + (values[i + 1] - values[i]) * wx
                    let bottom = values[i + rw] + (values[i + rw + 1] - values[i + rw]) * wx
                    return top + (bottom - top) * wy
                }
                var sum = 0.0
                var n = 0
                for j in 0..<stations.count {
                    let s = stations[j]
                    let off = delta + c * s
                    let qx = tx + ax * s + dx * off
                    let qy = ty + ay * s + dy * off
                    let w = widths[j]
                    let inner = w - 1.5
                    let outer = w + 0.5 + 0.06 * off + 1.75
                    // Edge pairs: just inside vs. just outside each strip edge, plus the center vs. the flanks.
                    let fPlus = probe(qx + mx * outer, qy + my * outer)
                    let fMinus = probe(qx - mx * outer, qy - my * outer)
                    var diff: Float = 0
                    var ref: Float = 0
                    var pairs = 0
                    if inner > 0.75 {
                        let iPlus = probe(qx + mx * inner, qy + my * inner)
                        if !fPlus.isNaN, !iPlus.isNaN {
                            diff += fPlus - iPlus
                            ref += fPlus
                            pairs += 1
                        }
                        let iMinus = probe(qx - mx * inner, qy - my * inner)
                        if !fMinus.isNaN, !iMinus.isNaN {
                            diff += fMinus - iMinus
                            ref += fMinus
                            pairs += 1
                        }
                    }
                    let center = probe(qx, qy)
                    if !center.isNaN {
                        if !fPlus.isNaN {
                            diff += fPlus - center
                            ref += fPlus
                            pairs += 1
                        }
                        if !fMinus.isNaN {
                            diff += fMinus - center
                            ref += fMinus
                            pairs += 1
                        }
                    }
                    guard pairs > 0 else { continue }
                    let st = Double(diff) / max(Double(ref), 12 * Double(pairs))
                    sum += min(max(st, -0.25), 0.6)
                    n += 1
                }
                return (sum / (Double(n) + 1.5), n)
            }
        }
    }
}

/// `Int(v)` for a finite `v` in [0, 2⁵²) without a trapping conversion: the floor of `v` added to 2⁵² lands exactly in
/// the mantissa bits. (Truncation, which `Int(_:)` does, is the floor for non-negative values.)
@inline(__always) func floorIndex(_ v: Double) -> Int {
    Int(truncatingIfNeeded: (v.rounded(.down) + 0x1p52).bitPattern & 0x000F_FFFF_FFFF_FFFF)
}
