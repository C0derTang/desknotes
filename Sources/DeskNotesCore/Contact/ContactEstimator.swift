import Foundation

/// Monocular pen-down estimator: fuses the tip–shadow gap, new ink behind the tip, hand scale, tip motion and tip
/// confidence with a logistic model, then debounces with hysteresis.
///
/// Per frame (ROI around the pen only, ~1 ms release at 960×720):
/// 1. Pen geometry: refine the pen line from its body edges, check the tip estimate is on the pen (a tip that slid
///    onto the shadow's tip, off the line through the grip or away from the end of the pen body, is skipped like a
///    missing tip) and move a tip that slid past the pen's end back to where the body begins.
/// 2. 3×3-smoothed ROI + mask of pen, hand and thin-ink pixels → shadow gap and contact-vs-lifted fit margin at the
///    learned light → ink trail vs. the background model (gain-normalized, stale values ignored) → background update
///    → hand-scale (jitter-scaled) and motion (jitter-scaled) readings.
/// 3. `p = σ(bias + Σ wᵢ·fᵢ)` → hysteresis with a refractory period after each release.
///
/// Ink keeps a stroke alive and confirms a touch, but cannot start a stroke from nothing: while up, its positive
/// term is gated by the probability of the other signals unless new ink is sustained (≥ 3 of the last 5 judged
/// frames, no clean trail); a trail left clean while the tip moved on weighs extra. Sustained ink that keeps
/// contradicting a clearly-lifted shadow reading makes the estimator distrust (and eventually relearn) the light.
/// Frames whose new ink confirms contact also calibrate the shadow (contact gap bias and divergence). A missing tip is
/// neutral for an ongoing debounce streak, and `framesToUp` consecutive missing tips release.
///
/// Every feature `fᵢ` is in [-1, 1] (positive = touching) and is reported in `ContactEstimate.signals` along with
/// the raw measurements (see `signalKeys`).
public struct ContactEstimator: ContactEstimating {
    /// Tuning.
    public struct Parameters: Sendable, Codable {
        /// Probability at or above which a frame counts toward going down.
        public var downThreshold = 0.6
        /// Probability below which a frame counts toward going up.
        public var upThreshold = 0.4
        /// Consecutive above-threshold frames needed to go down.
        public var framesToDown = 2
        /// Consecutive below-threshold frames needed to go up.
        public var framesToUp = 2
        /// Per-signal weights for the logistic fusion, keyed like `signals` (plus `"bias"`).
        public var weights: [String: Double]

        /// Default tuning (validated on synthetic Desk View scenes).
        public init() {
            weights = ContactEstimator.defaultWeights
        }

        private enum CodingKeys: String, CodingKey {
            case downThreshold, upThreshold, framesToDown, framesToUp, weights
        }

        /// Decodes leniently: missing fields keep their defaults and missing weight keys are filled from
        /// `ContactEstimator.defaultWeights`, so settings saved by an older build keep working.
        public init(from decoder: any Decoder) throws {
            self.init()
            let c = try decoder.container(keyedBy: CodingKeys.self)
            downThreshold = try c.decodeIfPresent(Double.self, forKey: .downThreshold) ?? downThreshold
            upThreshold = try c.decodeIfPresent(Double.self, forKey: .upThreshold) ?? upThreshold
            framesToDown = try c.decodeIfPresent(Int.self, forKey: .framesToDown) ?? framesToDown
            framesToUp = try c.decodeIfPresent(Int.self, forKey: .framesToUp) ?? framesToUp
            let stored = try c.decodeIfPresent([String: Double].self, forKey: .weights) ?? [:]
            weights = ContactEstimator.defaultWeights.merging(stored) { _, new in new }
        }
    }

    /// Default logistic weights: features are in [-1, 1], positive = touching.
    public static let defaultWeights: [String: Double] = [
        "bias": 0, "shadowGap": 1.2, "shadowMargin": 2.8, "inkTrail": 2, "handScale": 1, "tipMotion": 1,
        "tipConfidence": 0.5, "statePrior": 0.25,
    ]

    /// Keys present in `ContactEstimate.signals` on every frame with a tip (without a tip: `tipConfidence` = -1,
    /// `statePrior` and `tipRejected` only).
    ///
    /// Weighted features in [-1, 1] (positive = touching; `statePrior` is 0/1): `shadowGap`, `shadowMargin`,
    /// `inkTrail`, `handScale`, `tipMotion`, `tipConfidence`, `statePrior`. `refractory` (0/1): the stricter
    /// re-touch bar right after a release is active. Raw values: `shadowGapPixels` (px ≥ 0),
    /// `shadowGapNorm` (gap / palm), `shadowGapBias` (learned gap reading at confirmed contact, gap / palm),
    /// `shadowContrast` (relative darkness 0…0.6), `shadowConfidence` (0…1), `shadowNoise` (fit noise floor),
    /// `lightAngle` (rad, pixel space), `lightConfidence` (0…1), `shadowSlope` (divergence ≥ 0),
    /// `shadowObservability` (0…1), `shadowContactScore` / `shadowHoverScore` (best contact / clearly-lifted fit,
    /// relative darkness), `inkFound` / `inkClean` (judged trail positions), `inkRatio` (current / background 0…1),
    /// `handScaleRatio` (≈ 1), `handScaleJitter`
    /// (relative palm-size deviation while writing), `tipJitter` (palm/frame, running second-difference noise), `tipSpeed` (palm/s), `tipAxialJump` (palm/frame), `penRadius` (px), `penEdge` (edge
    /// strength, 8-bit units), `tipAxialShift` (px the tip was moved along the axis to the pen body's start),
    /// `tipRejected` (0 = tip used; 1 = off the line through the grip where a distinct, stronger pen body lies; 2 = not at
    /// the end of the pen body — the frame was skipped),
    /// `tipShadowContinuation` (0/1: shadow-like strip past a corrected tip; shadow features damped),
    /// `inkSustained` (0/1: new ink on ≥ 3 of the last 5 judged frames and no clean trail; opens the ink gate), `palm` (px), `logit`.
    public static let signalKeys = [
        "shadowGap", "shadowMargin", "inkTrail", "handScale", "tipMotion", "tipConfidence", "statePrior",
        "refractory", "handScaleJitter", "tipJitter", "shadowGapPixels", "shadowGapNorm",
        "shadowGapBias", "shadowContrast", "shadowConfidence", "shadowNoise", "lightAngle", "lightConfidence",
        "shadowSlope",
        "shadowObservability", "shadowContactScore",
        "shadowHoverScore", "inkFound", "inkClean", "inkRatio", "handScaleRatio", "tipSpeed", "tipAxialJump",
        "penRadius", "penEdge", "tipAxialShift", "tipRejected",
        "tipShadowContinuation", "inkSustained",
        "palm", "logit",
    ]

    /// Normalized gap (gap / palm) at which the shadow feature is neutral.
    static let gapReference = 0.022
    /// Normalized gap range over which the shadow feature goes from 0 to ±1.
    static let gapScale = 0.022

    /// Contact-minus-lifted fit difference (relative darkness) at which the margin feature saturates.
    static let marginScale = 0.05

    /// Frames after a release during which going down again in place needs `refractoryThreshold` and one extra frame.
    static let refractoryFrames = 4
    /// Extra weight of negative (clean-trail) ink evidence relative to found ink.
    static let cleanTrailFactor = 1.75

    /// Down threshold during the refractory period.
    static let refractoryThreshold = 0.7

    /// Judged-ink frames remembered for the sustained-ink test, and how many must show new ink.
    static let inkHistoryLength = 5
    static let sustainedInkFrames = 3
    /// Consecutive contradicting frames (sustained ink, shadow clearly lifted) before the learned light loses trust.
    static let contradictionFrames = 8

    /// Largest learned contact-gap bias (gap / palm).
    static let maxContactGapBias = 0.07

    /// Tuning; may be changed between frames.
    public var parameters: Parameters

    private var hysteresis = Hysteresis()
    private var shadow = ShadowGapSignal()
    private var ink = InkTrailSignal()
    private var handScale = HandScaleSignal()
    private var motion = MotionSignal()
    private var background = BackgroundModel()
    private var roi = SmoothedROI()
    private var mask = RegionMask()
    private var frameIndex = 0
    private var lastPalm: Double?
    private var lastTipPixel: Vec2?
    private var penRadius: Double?
    private var releaseTip: Vec2?
    /// Consecutive frames without a usable tip (missing or rejected).
    private var rejectedRun = 0
    /// Consecutive frames where sustained ink contradicts a clearly-lifted shadow reading.
    private var contradictionRun = 0
    /// Ink verdicts of the last judged frames: +1 new ink, -1 clean trail (cleared on release).
    private var inkHistory: [(frame: Int, verdict: Int8)] = []
    /// Typical shadow-gap reading (gap / palm) on frames where new ink confirms contact: removes the bias of a
    /// slightly wrong learned light or pen geometry from the gap feature.
    private var contactGapBias = 0.0

    /// Creates an estimator.
    public init(parameters: Parameters = .init()) {
        self.parameters = parameters
    }

    /// Forgets all temporal state: hysteresis, learned light, ink trail, background model and baselines.
    public mutating func reset() {
        hysteresis.reset()
        shadow.reset()
        ink.reset()
        handScale.reset()
        motion.reset()
        background.reset()
        frameIndex = 0
        lastPalm = nil
        lastTipPixel = nil
        penRadius = nil
        releaseTip = nil
        rejectedRun = 0
        contradictionRun = 0
        inkHistory.removeAll()
        contactGapBias = 0
    }

    /// Estimates contact for one frame. `tip` nil = no pen tip visible.
    public mutating func update(_ frame: FrameInput, tip: PenTipEstimate?) -> ContactEstimate {
        frameIndex += 1
        let p = parameters
        guard let tip, tip.position.x.isFinite, tip.position.y.isFinite else {
            return missingTip(frame, rejected: false)
        }

        let imageSize = frame.image.size
        let tipPx = frame.toPixels(tip.position)
        let handIndex =
            tip.handIndex.flatMap { $0 >= 0 && $0 < frame.hands.count ? $0 : nil }
            ?? Self.nearestHand(to: tipPx, in: frame)
        let hand = handIndex.map { frame.hands[$0] }
        let measuredPalm = hand.flatMap { HandMetrics.palmSize($0, imageSize: imageSize) }
        let palm = measuredPalm ?? lastPalm ?? 0.16 * Double(frame.image.width)
        lastPalm = palm
        let grip = hand.flatMap { Self.gripPoint($0, imageSize: imageSize) }

        // Pen geometry around the (noisy) tip estimate, refined from the pen body edges.
        var axis = tip.axis.map { $0.normalized } ?? .zero
        if axis == .zero, let grip { axis = (grip - tipPx).normalized }
        if axis == .zero { axis = Vec2(0.6, 0.8) }

        func observation(_ tip: Vec2) -> PenObservation {
            var length = 0.6 * palm
            if let grip {
                let along = (grip - tip).dot(axis)
                if along > 0 { length = min(max(along, 0.3 * palm), 1.1 * palm) }
            }
            return PenObservation(tip: tip, axis: axis, length: length, radius: 0.05 * palm, coneLength: 0.08 * length)
        }
        // The pen does not change width: a learned radius is the refinement prior.
        let initial = observation(tipPx)
        var (pen, edge) = PenLineRefiner.refine(initial, image: frame.image, palm: palm, radiusPrior: penRadius)
        // The pen passes between thumb and index. An estimate well off the line through the grip along the pen axis,
        // where the line through the grip shows the stronger pen body, is on something else (typically the shadow's
        // tip while hovering): skip the frame.
        if let grip {
            let off = (tipPx - grip).dot(axis.perpendicular)
            if abs(off) > max(7, 0.045 * palm) {
                let onLine = PenLineRefiner.refine(
                    observation(tipPx - axis.perpendicular * off), image: frame.image, palm: palm,
                    radiusPrior: penRadius)
                // Both searches can find the same pen (the line search reaches a few px); only a different, clearly
                // stronger line means the estimate was on something else.
                let apart = abs((onLine.pen.tip - pen.tip).dot(axis.perpendicular))
                if onLine.quality > 1.2 * edge, apart > 4 { return missingTip(frame, rejected: true, reason: 1) }
            }
        }
        if edge > 8 {
            let learned = penRadius.map { $0 + 0.1 * (pen.radius - $0) } ?? (0.5 * (pen.radius + initial.radius))
            penRadius = learned
            pen.radius = learned
        } else if let learned = penRadius {
            pen.radius = learned
        }
        pen.coneLength = 0.08 * pen.length
        let along = PenLineRefiner.refineAlongAxis(pen, image: frame.image)
        if along.implausible { return missingTip(frame, rejected: true, reason: 2) }
        pen = along.pen
        // A tip estimate that is not at the end of the pen body (it slid onto the shadow's tip or into the desk ahead)
        // says nothing about contact: the frame is skipped. A dark strip continuing past a tip that had to be corrected
        // (or could not be checked) is the same signature in a milder form: the shadow reading is damped.
        let shadowSuspect = along.continuesPastTip && (!along.confident || abs(along.shift) >= 6)

        // ROI: pen, its possible shadow and the recent ink trail.
        let maxGap = ShadowGapSignal.maxGap(palm: palm)
        let margin = maxGap + 0.6 * pen.length + pen.radius + 12
        let rect = PixelRect.around(
            [pen.tip, pen.tip + pen.axis * (0.7 * pen.length)], margin: margin, width: frame.image.width,
            height: frame.image.height)
        roi.compute(frame.luma, rect: rect)
        mask.reset(to: rect)
        mask.markThinDark(roi, distance: 3, contrast: 0.28)
        Self.maskPen(pen, smear: 0, palm: palm, into: &mask)
        // Motion blur smears the pen back along its path during the exposure: mask the swept pen too, or the smear
        // reads as a strip attached to the tip.
        if let last = lastTipPixel, last.distance(to: pen.tip) > 1.5 {
            var swept = pen
            swept.tip = pen.tip + (last - pen.tip) * 0.6
            Self.maskPen(swept, smear: 0, palm: palm, into: &mask)
            var mid = pen
            mid.tip = pen.tip + (last - pen.tip) * 0.3
            Self.maskPen(mid, smear: 0, palm: palm, into: &mask)
        }
        for h in frame.hands { Self.maskHand(h, palm: palm, imageSize: imageSize, into: &mask) }

        let shadowReading = shadow.measure(roi, mask: mask, pen: pen, palm: palm, contactBias: contactGapBias * palm)
        if shadowReading.lightConfidence >= 0.3 {
            Self.maskShadow(pen, reading: shadowReading, into: &mask)
        }
        let inkReading = ink.update(
            tip: pen.tip, frame: frameIndex, roi: roi, background: background, mask: mask, palm: palm)
        ink.markKeepOut(&mask, frame: frameIndex, palm: palm)
        background.update(
            roi, mask: mask, imageWidth: frame.image.width, imageHeight: frame.image.height,
            blockingBits: RegionMask.body | RegionMask.penShadow | RegionMask.trail, frame: frameIndex)
        let handReading = handScale.read(palm: hand.flatMap { HandScaleSignal.palmSize($0, imageSize: imageSize) })
        let motionReading = motion.update(tip: pen.tip, time: frame.timestamp, axis: pen.axis, palm: palm)
        lastTipPixel = pen.tip

        // Features in [-1, 1], positive = touching.
        let gapTerm = (Self.gapReference - (shadowReading.gapNormalized - contactGapBias)) / Self.gapScale
        let shadowTrust = shadowSuspect ? 0.3 : 1.0
        let fShadow = shadowTrust * shadowReading.confidence * min(max(gapTerm, -1), 1)
        // Contact vs. clearly-lifted hypotheses: how much better the best strip at the tip fits than the best
        // detached one (relative darkness), trusted as far as the light is known and observable.
        let marginTerm = (shadowReading.contactScore - shadowReading.hoverScore) / Self.marginScale
        let fMargin =
            shadowTrust * shadowReading.lightConfidence * shadowReading.observability * min(max(marginTerm, -1), 1)
        // Contact persists: a small prior toward the current state (on top of the hysteresis thresholds).
        let fState = hysteresis.isDown ? 1.0 : 0.0
        let fInk = inkReading.evidence
        let fHand = handReading.evidence * handReading.confidence
        let fMotion = motionReading.evidence
        // A confident tip says nothing about contact; an unsure one argues for releasing.
        let fTip = min(max((tip.confidence - 0.5) * 2, -1), 0)
        let w = p.weights
        var logit = w["bias", default: 0]
        logit += w["shadowGap", default: 0] * fShadow
        logit += w["shadowMargin", default: 0] * fMargin
        logit += w["statePrior", default: 0] * fState
        logit += w["handScale", default: 0] * fHand
        logit += w["tipMotion", default: 0] * fMotion
        logit += w["tipConfidence", default: 0] * fTip
        // A trail left clean while the tip moved on is near-certain evidence of hovering; it weighs more than ink.
        var inkTerm = w["inkTrail", default: 0] * fInk * (fInk < 0 ? Self.cleanTrailFactor : 1)
        // Ink judged on the recent frames: sustained new ink (≥ 3 of the last 5 judged frames, no clean trail among
        // them) is independent proof of writing, whatever the shadow says.
        // Verdicts older than `inkHistoryLength + 2` frames are dropped (a pen that stopped tells nothing new).
        if inkReading.found + inkReading.clean > 0 {
            inkHistory.append((frameIndex, inkReading.clean > 0 ? -1 : 1))
            if inkHistory.count > Self.inkHistoryLength { inkHistory.removeFirst() }
        }
        inkHistory.removeAll { frameIndex - $0.frame > Self.inkHistoryLength + 2 }
        let sustainedInk =
            inkHistory.filter { $0.verdict > 0 }.count >= Self.sustainedInkFrames
            && !inkHistory.contains { $0.verdict < 0 }
        if !hysteresis.isDown, inkTerm > 0, !sustainedInk {
            // Otherwise ink confirms a touch the other signals already suggest; it never starts one from nothing.
            let gate = min(max((Self.sigmoid(logit) - 0.3) / 0.25, 0), 1)
            inkTerm *= gate
        }
        logit += inkTerm
        let probability = Self.sigmoid(logit)
        // Refractory period: right after a release, touching down again at the same spot needs stronger and longer
        // evidence (a lift is often followed by a few ambiguous frames); moving away lifts the restriction.
        let refractory =
            !hysteresis.isDown && hysteresis.framesSinceRelease < Self.refractoryFrames
            && (releaseTip.map { $0.distance(to: pen.tip) < InkTrailSignal.minDistance(palm: palm) } ?? false)
        let wasDown = hysteresis.isDown
        let down = hysteresis.update(
            probability, down: refractory ? max(p.downThreshold, Self.refractoryThreshold) : p.downThreshold,
            up: p.upThreshold, framesToDown: refractory ? p.framesToDown + 1 : p.framesToDown,
            framesToUp: p.framesToUp)
        if wasDown, !down {
            releaseTip = pen.tip
            inkHistory.removeAll()
        }
        handScale.learn(isDown: down, probability: probability)
        if inkReading.found > 0, inkReading.clean == 0, shadowReading.confidence > 0.2 {
            // New ink behind the tip: the pen was down a frame or two ago, independently of the shadow.
            let reading = min(shadowReading.gapNormalized, Self.maxContactGapBias)
            contactGapBias += 0.15 * (reading - contactGapBias)
            if down { shadow.calibrateAtContact(roi, mask: mask, pen: pen) }
        }
        if sustainedInk, shadowReading.gapNormalized > Self.maxContactGapBias {
            contradictionRun += 1
        } else {
            contradictionRun = 0
        }
        if contradictionRun >= Self.contradictionFrames {
            // Writing (sustained ink) while the shadow keeps reading clearly lifted: the learned light is wrong, not the
            // ink. Lose trust in it (relearning it from scratch once trust is gone) instead of saturating the gap bias.
            shadow.distrustLight()
            contradictionRun = 0
        }
        rejectedRun = 0

        let signals: [String: Double] = [
            "shadowGap": fShadow, "shadowMargin": fMargin, "statePrior": fState, "refractory": refractory ? 1 : 0,
            "inkTrail": fInk, "handScale": fHand,
            "tipMotion": fMotion, "tipConfidence": fTip,
            "shadowGapPixels": shadowReading.gapPixels, "shadowGapNorm": shadowReading.gapNormalized,
            "shadowGapBias": contactGapBias,
            "shadowContrast": shadowReading.contrast, "shadowConfidence": shadowReading.confidence,
            "shadowNoise": shadowReading.noiseFloor, "lightAngle": shadowReading.lightAngle,
            "lightConfidence": shadowReading.lightConfidence, "shadowSlope": shadowReading.slope,
            "shadowObservability": shadowReading.observability,
            "shadowContactScore": shadowReading.contactScore,
            "shadowHoverScore": shadowReading.hoverScore,
            "inkFound": Double(inkReading.found), "inkClean": Double(inkReading.clean),
            "inkRatio": inkReading.minRatio, "handScaleRatio": handReading.ratio,
            "handScaleJitter": handReading.jitter, "tipJitter": motionReading.jitter, "tipSpeed": motionReading.speed,
            "tipAxialJump": motionReading.axialJump, "penRadius": pen.radius, "penEdge": edge,
            "tipAxialShift": along.shift, "tipRejected": 0, "inkSustained": sustainedInk ? 1 : 0,
            "tipShadowContinuation": shadowSuspect ? 1 : 0,
            "palm": palm,
            "logit": logit,
        ]
        return ContactEstimate(probability: probability, isDown: down, signals: signals)
    }

    /// A frame without a usable tip: neutral for an ongoing debounce streak, and `framesToUp` consecutive missing tips
    /// release. Rejected tips (on something else than the pen) hold the state for `framesToUp` frames and then count
    /// as missing, so a tip stuck on the shadow releases after `2 × framesToUp` frames instead of holding a stroke
    /// open in the air.
    /// `reason` is reported as `tipRejected` for rejected tips.
    private mutating func missingTip(_ frame: FrameInput, rejected: Bool, reason: Double = 1) -> ContactEstimate {
        let p = parameters
        _ = motion.update(tip: nil, time: frame.timestamp, axis: Vec2(0, 1), palm: 1)
        _ = handScale.read(palm: nil)
        rejectedRun += 1
        let wasDown = hysteresis.isDown
        var down = hysteresis.isDown
        // The first `framesToUp` rejections hold the state; after that they count as missing tips.
        if !rejected || rejectedRun > max(p.framesToUp, 1) {
            down = hysteresis.update(
                nil, down: p.downThreshold, up: p.upThreshold, framesToDown: p.framesToDown, framesToUp: p.framesToUp)
        }
        if wasDown, !down { releaseTip = lastTipPixel }
        if !rejected { lastTipPixel = nil }
        let signals = [
            "tipConfidence": -1.0, "statePrior": hysteresis.isDown ? 1.0 : 0.0, "tipRejected": rejected ? reason : 0,
        ]
        return ContactEstimate(probability: 0, isDown: down, signals: signals)
    }

    // MARK: - Helpers

    static func sigmoid(_ x: Double) -> Double { 1 / (1 + exp(-x)) }

    /// Index of the hand whose grip point is nearest to `tip` (pixel space), within 1.5 palm sizes.
    static func nearestHand(to tip: Vec2, in frame: FrameInput) -> Int? {
        let size = frame.image.size
        var best: (Int, Double)?
        for (i, h) in frame.hands.enumerated() {
            guard let g = gripPoint(h, imageSize: size), let palm = HandMetrics.palmSize(h, imageSize: size) else {
                continue
            }
            let d = g.distance(to: tip)
            if d <= 1.5 * palm, d < (best?.1 ?? .infinity) { best = (i, d) }
        }
        return best?.0
    }

    /// Thumb-tip/index-tip midpoint in pixel space.
    static func gripPoint(_ hand: HandObservation, imageSize: Vec2) -> Vec2? {
        let pts = [hand.point(.thumbTip), hand.point(.indexTip)].compactMap { $0 }
        guard !pts.isEmpty else { return nil }
        return pts.reduce(Vec2.zero, +) / Double(pts.count) * imageSize
    }

    /// Marks the pen body (conical nib + body + a stretch past the grip) as not observable.
    static func maskPen(_ pen: PenObservation, smear: Double, palm: Double, into mask: inout RegionMask) {
        let pad = 1.5 + min(smear, 0.05 * palm)
        let back = pen.tip - pen.axis * (1 + pad * 0.5)
        let coneEnd = pen.tip + pen.axis * pen.coneLength
        let end = pen.tip + pen.axis * (pen.length + 0.45 * palm)
        mask.fillCapsule(back, coneEnd, ra: 1.2 + pad, rb: pen.radius + pad, bit: RegionMask.body)
        mask.fillCapsule(coneEnd, end, ra: pen.radius + pad, rb: pen.radius + pad, bit: RegionMask.body)
    }

    /// Marks a hand (finger capsules, palm polygon, forearm) as not observable.
    static func maskHand(_ hand: HandObservation, palm: Double, imageSize: Vec2, into mask: inout RegionMask) {
        let size = HandMetrics.palmSize(hand, imageSize: imageSize) ?? palm
        let r = 0.13 * size
        func px(_ j: HandJoint) -> Vec2? {
            hand.point(j, minConfidence: HandMetrics.minJointConfidence).map { $0 * imageSize }
        }
        for finger in Finger.allCases {
            let chain = finger.joints.compactMap(px)
            for i in 1..<max(chain.count, 1) {
                mask.fillCapsule(chain[i - 1], chain[i], ra: r, rb: r * 0.85, bit: RegionMask.body)
            }
        }
        let palmJoints: [HandJoint] = [.wrist, .thumbCMC, .indexMCP, .middleMCP, .ringMCP, .littleMCP]
        var polygon = palmJoints.compactMap(px)
        if let wrist = px(.wrist), let middle = px(.middleMCP) {
            let forward = (middle - wrist).normalized
            let side = forward.perpendicular
            polygon += [wrist + side * (0.35 * size), wrist - side * (0.35 * size)]
            mask.fillCapsule(
                wrist, wrist - forward * (1.2 * size), ra: 0.4 * size, rb: 0.5 * size, bit: RegionMask.body)
        }
        mask.fillConvexPolygon(polygon, margin: 0.08 * size, bit: RegionMask.body)
    }

    /// Marks the predicted pen-shadow strip (current gap, learned light) so the background model does not learn it.
    static func maskShadow(_ pen: PenObservation, reading: ShadowReading, into mask: inout RegionMask) {
        let d = Vec2(cos(reading.lightAngle), sin(reading.lightAngle))
        let a = pen.tip + d * reading.gapPixels
        let far = pen.length * 1.1
        let b = pen.tip + pen.axis * far + d * (reading.gapPixels + reading.slope * far)
        let r = pen.radius + 3 + 0.06 * (reading.gapPixels + reading.slope * far)
        mask.fillCapsule(a, b, ra: 3, rb: r, bit: RegionMask.penShadow)
    }
}
