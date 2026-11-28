import Foundation

/// Pen-grip decision for one hand: landmarks propose, image evidence confirms.
///
/// - Landmark grip: thumb-tip–index-tip pinch below `maxPenPinchRatio` palm sizes with the index finger neither
///   straight nor folded into a fist. Sufficient on its own (clean synthetic / well-tracked hands).
/// - Image grip: real Desk View writing hands often hide the pinch (back of the hand to the camera, fingertip
///   landmarks off by a large fraction of the palm, the index finger looking straight from above). When the
///   landmarks only loosely suggest a grip — a thumb or index tip present, and the two within
///   `maxProposalPinchRatio` palm sizes when both are — the pen is
///   looked for in the image with `PenTraceDetector` (Desk View direction prior and skin-exit requirement): a
///   pen-wide, well-supported body that leaves the fingers and ends `minPenLength`…`maxPenLength` palm sizes from
///   the grip, at a tip that is not on skin, standing out from the desk on both sides (`minBodyContrast`),
///   confirms the grip. `HandRoleClassifier` additionally requires the evidence on consecutive frames.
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
        /// Image evidence: minimum trace confidence.
        public var minEvidenceConfidence: Double = 0.6
        /// Image evidence: minimum fraction of the grip → tip span supported by a pen-wide bar.
        public var minEvidenceSupport: Double = 0.75
        /// Image evidence: minimum median luma contrast of the pen body against the desk on both sides (8-bit),
        /// measured over `contrastLength` palm sizes behind the tip.
        public var minBodyContrast: Double = 15
        public var contrastLength: Double = 0.3
        /// Image evidence: grip → tip distance range, in palm sizes.
        public var minPenLength: Double = 0.25
        public var maxPenLength: Double = 1.4
        /// Direction the tip usually points from the grip (pixel space); Desk View writers sit at the bottom.
        public var directionPrior: Vec2? = Vec2(0, -1)

        /// Default parameters.
        public init() {}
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

    /// Image evidence: the traced pen held by `hand`, or nil when no convincing pen leaves the fingers.
    /// `prior` (image space, e.g. last frame's evidence tip) narrows the search; without a result near it the
    /// whole fan is searched again.
    public func penEvidence(_ hand: HandObservation, in frame: FrameInput, prior: Vec2? = nil) -> PenTipEstimate? {
        let size = frame.image.size
        guard let scale = PenGeometry.handScale(hand, imageSize: size),
            let grip = PenGeometry.gripPoint(hand, imageSize: size)
        else { return nil }
        let tracer = PenTraceDetector(directionPrior: parameters.directionPrior, requireSkinExit: true)
        let priorEstimate = prior.map { PenTipEstimate(position: $0, confidence: 1, source: .imageTrace) }
        var traced = tracer.traceDetailed(frame, hand: hand, prior: priorEstimate)
        if traced == nil && prior != nil { traced = tracer.traceDetailed(frame, hand: hand, prior: nil) }
        guard let result = traced else { return nil }
        let p = parameters
        let tip = frame.toPixels(result.estimate.position)
        let length = tip.distance(to: grip) / scale
        guard result.estimate.confidence >= p.minEvidenceConfidence, result.support >= p.minEvidenceSupport,
            length >= p.minPenLength, length <= p.maxPenLength,
            !PenGeometry.isSkin(PenGeometry.color(frame.image, at: tip)),
            let axis = result.estimate.axis,
            PenGeometry.bodyContrast(
                frame.image, tip: tip, axis: axis, width: result.width, length: p.contrastLength * scale)
                >= Float(p.minBodyContrast)
        else { return nil }
        return result.estimate
    }

    /// Image grip: a landmark proposal confirmed by image evidence (see `penEvidence`); returns the evidence.
    public func imageGrip(_ hand: HandObservation, in frame: FrameInput, prior: Vec2? = nil) -> PenTipEstimate? {
        guard proposesGrip(hand, imageSize: frame.image.size) else { return nil }
        return penEvidence(hand, in: frame, prior: prior)
    }

    /// Single-frame decision: landmark grip, or image grip.
    public func isPenGrip(_ hand: HandObservation, in frame: FrameInput) -> Bool {
        landmarkGrip(hand, imageSize: frame.image.size) || imageGrip(hand, in: frame) != nil
    }
}
