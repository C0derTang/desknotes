import Foundation

/// Pen-grip decision for one hand: landmarks propose, image evidence confirms.
///
/// - Landmark grip: thumb-tip–index-tip pinch below `maxPenPinchRatio` palm sizes with the index finger neither
///   straight nor folded into a fist. Sufficient on its own (clean synthetic / well-tracked hands).
/// - Image grip: real Desk View writing hands often hide the pinch (back of the hand to the camera, fingertip
///   landmarks off by a large fraction of the palm, the index finger looking straight from above). When the
///   landmarks only loosely suggest a grip — a thumb or index tip present, and the two within
///   `maxProposalPinchRatio` palm sizes when both are — the pen is looked for in the image with `PenTraceDetector`
///   (the context's direction prior and skin-exit switch — see `PenTraceContext`): a traced body that leaves the
///   fingers (or, without a visible skin exit, the fallback trace's pen-like body), ends `minPenLength`…`maxPenLength`
///   palm sizes from the grip at a tip that is not on skin, and stands out from the desk on both sides is evidence.
///   `Evidence.isStrong` (higher confidence / support / contrast, and for the fallback trace a dark nib) is what a
///   hand needs to *become* a pen grip; weak evidence only keeps an existing one (hysteresis, see
///   `HandRoleClassifier`, which also requires several recent frames of evidence).
public struct PenGripClassifier: Sendable {
    /// Thresholds (hand-relative, see `HandMetrics`).
    public struct Parameters: Sendable {
        /// Landmark grip: thumbTip–indexTip distance / palm size must be below this.
        public var maxPenPinchRatio: Double = 0.45
        /// Landmark grip: index extension must be below this ("not fully extended").
        public var maxPenIndexExtension: Double = 0.95
        /// Landmark grip: index extension must be at least this (rules out a fist, whose thumb covers the index).
        public var minPenIndexExtension: Double = 0.1
        /// Image grip proposal: thumbTip–indexTip distance / palm size must be below this.
        public var maxProposalPinchRatio: Double = 1.2
        /// Strong / weak evidence: minimum trace confidence.
        public var strongConfidence: Double = 0.6
        public var weakConfidence: Double = 0.35
        /// Strong / weak evidence: minimum fraction of the grip → tip span supported by a pen-wide bar.
        public var strongSupport: Double = 0.75
        public var weakSupport: Double = 0.5
        /// Strong / weak evidence: minimum median luma contrast (8-bit) of the pen body against the desk on both
        /// sides, measured over `contrastLength` palm sizes behind the tip.
        public var strongContrast: Double = 15
        public var weakContrast: Double = 10
        public var contrastLength: Double = 0.3
        /// Evidence: grip → tip distance range, in palm sizes (strong evidence: at most `maxStrongPenLength`).
        public var minPenLength: Double = 0.25
        public var maxStrongPenLength: Double = 1.4
        public var maxPenLength: Double = 1.8
        /// Strong evidence from the fallback trace (no visible skin exit): the nib dark along its length, at most this
        /// fraction of the desk's luma (`PenTraceDetector.sustainedNibDarkness`).
        public var maxFallbackNibDarkness: Double = 0.45
        /// For a hand that is not already a pen grip, the fallback trace (no visible skin exit) is skipped with more
        /// than `maxExtendedFingersForFallback` extended long (non-thumb) fingers (an open, spread or two-finger
        /// hand), and its evidence cannot be strong with more than `maxExtendedFingersForStrongFallback` (index-only
        /// pointing): a finger's shaded edge ending on handwriting looks like a pen without a skin exit. A pen grip
        /// keeps the full fallback (real writing hands often read as pointing).
        public var maxExtendedFingersForFallback: Int = 1
        public var maxExtendedFingersForStrongFallback: Int = 0

        /// Default parameters.
        public init() {}
    }

    /// How a hand may use the fallback trace (no visible skin exit).
    public enum FallbackUse: Sendable, Equatable {
        /// Traced; the evidence may be strong.
        case full
        /// Traced; the evidence is weak at most (keeps a grip, never makes one).
        case weakOnly
        /// Not traced.
        case off
    }

    /// Image evidence of a pen held by a hand.
    public struct Evidence: Sendable, Equatable {
        /// The traced tip.
        public var tip: PenTipEstimate
        /// Whether the evidence is strong enough to make a hand a pen grip (weak evidence only keeps one).
        public var isStrong: Bool
    }

    /// Current parameters.
    public var parameters: Parameters

    /// Creates a classifier.
    public init(parameters: Parameters = .init()) {
        self.parameters = parameters
    }

    /// Landmark-only grip: a thumb–index pinch with a bent (not straight, not fisted) index finger.
    public func landmarkGrip(_ hand: HandObservation, imageSize: Vec2) -> Bool {
        guard let index = HandMetrics.extension(of: .index, in: hand, imageSize: imageSize),
            let pinch = HandMetrics.pinchRatio(hand, imageSize: imageSize)
        else { return false }
        let p = parameters
        return pinch < p.maxPenPinchRatio && index < p.maxPenIndexExtension && index >= p.minPenIndexExtension
    }

    /// Whether the landmarks loosely suggest a grip worth checking in the image.
    public func proposesGrip(_ hand: HandObservation, imageSize: Vec2) -> Bool {
        guard let scale = PenGeometry.handScale(hand, imageSize: imageSize),
            PenGeometry.gripPoint(hand, imageSize: imageSize) != nil
        else { return false }
        if let thumb = HandMetrics.pixel(.thumbTip, hand, imageSize),
            let indexTip = HandMetrics.pixel(.indexTip, hand, imageSize),
            thumb.distance(to: indexTip) / scale >= parameters.maxProposalPinchRatio
        {
            return false
        }
        return true
    }

    /// Image evidence of the pen held by `hand`, or nil when no pen-like body leaves the fingers. `prior` (image
    /// space, e.g. the last evidence tip) narrows the search. With a `context` (shared with the tip stage), the
    /// skin-exit switch comes from it and the trace is cached there for `handIndex`.
    public func penEvidence(
        _ hand: HandObservation, in frame: FrameInput, prior: Vec2? = nil, context: PenTraceContext? = nil,
        handIndex: Int = 0, fallback: FallbackUse = .full
    ) -> Evidence? {
        let size = frame.image.size
        guard let scale = PenGeometry.handScale(hand, imageSize: size),
            let grip = PenGeometry.gripPoint(hand, imageSize: size)
        else { return nil }
        let skin = context?.skinExitApplies(frame) ?? true
        // The direction prior is the context's (shared with the tip stage); Desk View's default without one.
        let direction =
            context.map { $0.directionPrior(imageSize: size) }
            ?? PenTraceContext.pixelDirection(PenTraceContext.defaultImageDirection, imageSize: size)
        let tracer = PenTraceDetector(directionPrior: direction, requireSkinExit: skin)
        let priorEstimate = prior.map { PenTipEstimate(position: $0, confidence: 1, source: .imageTrace) }
        let traced = tracer.traceDetailed(
            frame, hand: hand, prior: priorEstimate, allowFallback: fallback != .off, memo: context)
        context?.store(traced, frame, handIndex: handIndex)
        guard let result = traced, let axis = result.estimate.axis else { return nil }
        let p = parameters
        let tip = frame.toPixels(result.estimate.position)
        let length = tip.distance(to: grip) / scale
        let confidence = result.estimate.confidence
        guard confidence >= p.weakConfidence, result.support >= p.weakSupport, length >= p.minPenLength,
            length <= p.maxPenLength, !PenGeometry.isSkin(PenGeometry.color(frame.image, at: tip))
        else { return nil }
        let contrast = Double(
            PenGeometry.bodyContrast(
                frame.image, tip: tip, axis: axis, width: result.width, length: p.contrastLength * scale))
        guard contrast >= p.weakContrast else { return nil }
        // A fallback trace (no visible skin exit) also needs a dark nib to be strong: without the skin exit, blurred
        // finger edges and hand-shadow bands are pen-like too.
        let nibOK =
            result.path != .fallback
            || (fallback == .full && (result.nibDarkness ?? 1) <= p.maxFallbackNibDarkness)
        let strong =
            confidence >= p.strongConfidence && result.support >= p.strongSupport && contrast >= p.strongContrast
            && length <= p.maxStrongPenLength && nibOK
        return Evidence(tip: result.estimate, isStrong: strong)
    }

    /// Image grip: a landmark proposal with image evidence (see `penEvidence`).
    public func imageGrip(
        _ hand: HandObservation, in frame: FrameInput, prior: Vec2? = nil, context: PenTraceContext? = nil,
        handIndex: Int = 0, fallback: FallbackUse = .full
    ) -> Evidence? {
        guard proposesGrip(hand, imageSize: frame.image.size) else { return nil }
        return penEvidence(hand, in: frame, prior: prior, context: context, handIndex: handIndex, fallback: fallback)
    }

    /// How `hand` may use the fallback trace: fully when it already is a pen grip, else by its extended long fingers
    /// (`PointingClassifier.extendedLongFingers`, see `maxExtendedFingersForFallback`).
    public func fallbackUse(_ hand: HandObservation, imageSize: Vec2, isPenGrip: Bool) -> FallbackUse {
        if isPenGrip { return .full }
        let extended = PointingClassifier.extendedLongFingers(hand, imageSize: imageSize)
        if extended > parameters.maxExtendedFingersForFallback { return .off }
        return extended > parameters.maxExtendedFingersForStrongFallback ? .weakOnly : .full
    }

    /// Single-frame decision: landmark grip, or strong image evidence.
    public func isPenGrip(_ hand: HandObservation, in frame: FrameInput) -> Bool {
        landmarkGrip(hand, imageSize: frame.image.size) || imageGrip(hand, in: frame)?.isStrong == true
    }
}
