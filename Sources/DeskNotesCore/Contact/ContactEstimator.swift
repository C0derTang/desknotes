import Foundation

/// Monocular pen-down estimator: fuses the tip–shadow gap, new ink behind the tip, hand scale, tip motion and tip
/// confidence with a logistic model, then debounces with hysteresis.
///
/// Per frame (ROI around the pen only, ~0.9 ms release at 960×720): refine the pen line from its body edges →
/// 3×3-smoothed ROI + mask of pen, hand and thin-ink pixels → shadow gap and contact-vs-lifted fit margin (learned
/// light) → ink trail vs. the background model → background update → hand-scale and motion readings →
/// `p = σ(bias + Σ wᵢ·fᵢ)` → hysteresis. Ink keeps a stroke alive and confirms a touch, but cannot start a stroke from
/// nothing: while up, its positive term is gated by the probability of the other signals. Frames whose new ink
/// confirms contact also calibrate the shadow (contact gap bias and divergence), so a slightly wrong learned light
/// does not read as a lift. A missing tip is neutral for an ongoing debounce streak, and `framesToUp` consecutive
/// missing tips release.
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
    }

    /// Default logistic weights: features are in [-1, 1], positive = touching.
    public static let defaultWeights: [String: Double] = [
        "bias": 0, "shadowGap": 1.2, "shadowMargin": 2.8, "inkTrail": 2, "handScale": 1, "tipMotion": 1,
        "tipConfidence": 0.5, "statePrior": 0.25,
    ]

    /// Keys present in `ContactEstimate.signals` on every frame with a tip (without a tip: `tipConfidence` = -1 and
    /// `statePrior` only).
    ///
    /// Weighted features in [-1, 1] (positive = touching; `statePrior` is 0/1): `shadowGap`, `shadowMargin`,
    /// `inkTrail`, `handScale`, `tipMotion`, `tipConfidence`, `statePrior`. Raw values: `shadowGapPixels` (px ≥ 0),
    /// `shadowGapNorm` (gap / palm), `shadowGapBias` (learned gap reading at confirmed contact, gap / palm),
    /// `shadowContrast` (relative darkness 0…0.6), `shadowConfidence` (0…1), `shadowNoise` (fit noise floor),
    /// `lightAngle` (rad, pixel space), `lightConfidence` (0…1), `shadowSlope` (divergence ≥ 0),
    /// `shadowObservability` (0…1), `shadowContactScore` / `shadowHoverScore` (best contact / clearly-lifted fit,
    /// relative darkness), `inkFound` / `inkClean` (judged trail positions), `inkRatio` (current / background 0…1),
    /// `handScaleRatio` (≈ 1), `tipSpeed` (palm/s), `tipAxialJump` (palm/frame), `penRadius` (px), `penEdge` (edge
    /// strength, 8-bit units), `palm` (px), `logit`.
    public static let signalKeys = [
        "shadowGap", "shadowMargin", "inkTrail", "handScale", "tipMotion", "tipConfidence", "statePrior",
        "shadowGapPixels", "shadowGapNorm",
        "shadowGapBias", "shadowContrast", "shadowConfidence", "shadowNoise", "lightAngle", "lightConfidence",
        "shadowSlope",
        "shadowObservability", "shadowContactScore",
        "shadowHoverScore", "inkFound", "inkClean", "inkRatio", "handScaleRatio", "tipSpeed", "tipAxialJump",
        "penRadius", "penEdge",
        "palm", "logit",
    ]

    /// Normalized gap (gap / palm) at which the shadow feature is neutral.
    static let gapReference = 0.022
    /// Normalized gap range over which the shadow feature goes from 0 to ±1.
    static let gapScale = 0.022

    /// Contact-minus-lifted fit difference (relative darkness) at which the margin feature saturates.
    static let marginScale = 0.05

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
        contactGapBias = 0
    }

    /// Estimates contact for one frame. `tip` nil = no pen tip visible.
    public mutating func update(_ frame: FrameInput, tip: PenTipEstimate?) -> ContactEstimate {
        frameIndex += 1
        let p = parameters
        guard let tip, tip.position.x.isFinite, tip.position.y.isFinite else {
            _ = motion.update(tip: nil, time: frame.timestamp, axis: Vec2(0, 1), palm: 1)
            _ = handScale.read(palm: nil)
            lastTipPixel = nil
            let down = hysteresis.update(
                nil, down: p.downThreshold, up: p.upThreshold, framesToDown: p.framesToDown, framesToUp: p.framesToUp)
            let signals = ["tipConfidence": -1.0, "statePrior": hysteresis.isDown ? 1.0 : 0.0]
            return ContactEstimate(probability: 0, isDown: down, signals: signals)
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
        var length = 0.6 * palm
        if let grip {
            let along = (grip - tipPx).dot(axis)
            if along > 0 { length = min(max(along, 0.3 * palm), 1.1 * palm) }
        }
        let initial = PenObservation(
            tip: tipPx, axis: axis, length: length, radius: 0.05 * palm, coneLength: 0.08 * length)
        // The pen's width does not change: once learned, search only around it.
        var (pen, edge) = PenLineRefiner.refine(initial, image: frame.image, palm: palm, radiusPrior: penRadius)
        if edge > 8 {
            let learned = penRadius.map { $0 + 0.1 * (pen.radius - $0) } ?? (0.5 * (pen.radius + initial.radius))
            penRadius = learned
            pen.radius = learned
        } else if let learned = penRadius {
            pen.radius = learned
        }
        pen.coneLength = 0.08 * pen.length

        // ROI: pen, its possible shadow and the recent ink trail.
        let maxGap = ShadowGapSignal.maxGap(palm: palm)
        let margin = maxGap + 0.6 * pen.length + pen.radius + 12
        let rect = PixelRect.around(
            [pen.tip, pen.tip + pen.axis * (0.7 * pen.length)], margin: margin, width: frame.image.width,
            height: frame.image.height)
        roi.compute(frame.luma, rect: rect)
        mask.reset(to: rect)
        mask.markThinDark(roi, distance: 3, contrast: 0.28)
        let smear = lastTipPixel.map { 0.5 * $0.distance(to: pen.tip) } ?? 0
        Self.maskPen(pen, smear: smear, palm: palm, into: &mask)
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
            blockingBits: RegionMask.body | RegionMask.penShadow | RegionMask.trail)
        let handReading = handScale.read(palm: measuredPalm)
        let motionReading = motion.update(tip: pen.tip, time: frame.timestamp, axis: pen.axis, palm: palm)
        lastTipPixel = pen.tip

        // Features in [-1, 1], positive = touching.
        let gapTerm = (Self.gapReference - (shadowReading.gapNormalized - contactGapBias)) / Self.gapScale
        let fShadow = shadowReading.confidence * min(max(gapTerm, -1), 1)
        // Contact vs. clearly-lifted hypotheses: how much better the best strip at the tip fits than the best
        // detached one (relative darkness), trusted as far as the light is known and observable.
        let marginTerm = (shadowReading.contactScore - shadowReading.hoverScore) / Self.marginScale
        let fMargin = shadowReading.lightConfidence * shadowReading.observability * min(max(marginTerm, -1), 1)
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
        var inkTerm = w["inkTrail", default: 0] * fInk
        if !hysteresis.isDown, inkTerm > 0 {
            // Ink confirms a touch the other signals already suggest; it never starts one from nothing.
            let gate = min(max((Self.sigmoid(logit) - 0.3) / 0.25, 0), 1)
            inkTerm *= gate
        }
        logit += inkTerm
        let probability = Self.sigmoid(logit)
        let down = hysteresis.update(
            probability, down: p.downThreshold, up: p.upThreshold, framesToDown: p.framesToDown,
            framesToUp: p.framesToUp)
        handScale.learn(isDown: down, probability: probability)
        if inkReading.found > 0, inkReading.clean == 0, shadowReading.confidence > 0.2 {
            // New ink behind the tip: the pen was down a frame or two ago, independently of the shadow.
            let reading = min(shadowReading.gapNormalized, Self.maxContactGapBias)
            contactGapBias += 0.15 * (reading - contactGapBias)
            if down { shadow.calibrateAtContact(roi, mask: mask, pen: pen) }
        }

        let signals: [String: Double] = [
            "shadowGap": fShadow, "shadowMargin": fMargin, "statePrior": fState, "inkTrail": fInk, "handScale": fHand,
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
            "inkRatio": inkReading.minRatio, "handScaleRatio": handReading.ratio, "tipSpeed": motionReading.speed,
            "tipAxialJump": motionReading.axialJump, "penRadius": pen.radius, "penEdge": edge, "palm": palm,
            "logit": logit,
        ]
        return ContactEstimate(probability: probability, isDown: down, signals: signals)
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
