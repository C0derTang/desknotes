import Foundation

/// Composite pen-tip detector with temporal tracking.
///
/// - `.auto`: image trace from the grip hand (`PenTraceDetector`), falling back to landmark extrapolation.
/// - `.colorMarker`: color-marker band (`ColorMarkerDetector`), then the trace, then extrapolation.
///
/// Temporal state: a constant-velocity prediction from the last accepted tips narrows the search and rejects
/// outliers (a jump of more than `maxJumpPalms` palm sizes from the prediction without strong image support).
/// Recent traced pen lengths (in palm units) and the traced axis' angle relative to the hand drive the fallback
/// extrapolation. Without a grip hand, `.auto` returns nil.
///
/// Real Desk View frames (`requireSkinExit`, when `PenTraceContext.skinExitApplies`): the trace runs in skin-exit
/// mode, reusing the grip check's trace of the frame when it passes the gate; image support never excuses a jump of
/// more than `maxSkinJumpPalms` (the frames are full of pen-like structures) unless the next frame confirms the new
/// tip; landmark extrapolation is not used (landmarks are 50–150 px off on real hands). Whenever no trace is accepted,
/// the last accepted tip is held for up to `maxHoldFrames` frames while it is recent.
public struct PenTipDetector: PenTipDetecting {
    /// Which image evidence locates the tip.
    public enum Mode: String, Sendable, Codable, CaseIterable {
        /// Trace the pen body from the grip; fall back to landmark extrapolation.
        case auto
        /// Track a colored marker band near the tip.
        case colorMarker
    }

    /// Detector settings.
    public struct Parameters: Sendable {
        /// Detection mode.
        public var mode: Mode = .auto
        /// Marker color for `.colorMarker` (8-bit RGB).
        public var markerColor: (r: UInt8, g: UInt8, b: UInt8) = (230, 40, 60)
        /// Marker hue tolerance as a fraction of the 120° between primaries (0.12 = ±14.4°).
        public var markerTolerance: Double = 0.12
        /// Pixel-space direction the tip usually points from the grip. Desk View frames put the writer at the
        /// bottom, so pens point up (away from the user); nil = any orientation.
        public var directionPrior: Vec2? = Vec2(0, -1)
        /// Whether the traced pen must emerge from skin (the fingers).
        public var requireSkinExit = true

        /// Default parameters.
        public init() {}
    }

    /// Current settings (changes take effect on the next frame).
    public var parameters: Parameters

    /// Pen-tracing state shared with the engine's pen-grip check (trace cache, skin-exit switch).
    public let context: PenTraceContext

    /// Creates a detector. Pass the `context` given to the engine's `HandRoleClassifier` so a frame's pen is traced
    /// once; by default the detector keeps its own.
    public init(parameters: Parameters = .init(), context: PenTraceContext = PenTraceContext()) {
        self.parameters = parameters
        self.context = context
    }

    /// Locates the tip in `frame` for the grip hand at `handIndex` (nil = no grip hand).
    public mutating func detect(_ frame: FrameInput, handIndex: Int?) -> PenTipEstimate? {
        let size = frame.image.size
        let t = frame.timestamp
        let index = handIndex.flatMap { $0 >= 0 && $0 < frame.hands.count ? $0 : nil }
        let hand = index.map { frame.hands[$0] }
        let palm = hand.flatMap { PenGeometry.handScale($0, imageSize: size) }
        let predicted = prediction(at: t)

        if parameters.mode == .colorMarker {
            let marker = ColorMarkerDetector(color: parameters.markerColor, tolerance: parameters.markerTolerance)
            let prior = predicted.map { frame.toNormalized($0) }
            if let found = marker.locateDetailed(frame, hand: hand, prior: prior) {
                var estimate = found.estimate
                estimate.confidence *= markerStability(found.area)
                estimate.handIndex = index
                record(frame.toPixels(estimate.position), at: t)
                markerAreas.append(found.area)
                if markerAreas.count > Self.historyLength { markerAreas.removeFirst() }
                return estimate
            }
        }

        defer { lastFrameTime = t }
        guard let hand, let index, let palm, let grip = PenGeometry.gripPoint(hand, imageSize: size) else {
            forgetMotion()
            pending = nil
            return nil
        }
        let priorEstimate = predicted.map {
            PenTipEstimate(position: frame.toNormalized($0), confidence: 1, source: .imageTrace)
        }
        let skin = parameters.requireSkinExit && context.skinExitApplies(frame)
        let tracer = PenTraceDetector(directionPrior: parameters.directionPrior, requireSkinExit: skin)
        var traced: PenTraceDetector.Result?
        if skin {
            // Gate on the last accepted tip, not on a velocity extrapolation: writing moves a few px per frame,
            // and through held frames an extrapolation runs away from a pen that stopped.
            let anchor = history.last.flatMap { t >= $0.time && t - $0.time <= Self.maxPredictionAge ? $0 : nil }
            let gatePrior = anchor.map {
                PenTipEstimate(position: frame.toNormalized($0.position), confidence: 1, source: .imageTrace)
            }
            traced = gatedRealTrace(frame, hand: hand, index: index, palm: palm, tracer: tracer, prior: gatePrior)
        } else {
            traced = tracer.traceDetailed(frame, hand: hand, prior: priorEstimate)
            if let predicted, traced.map({ !supported($0, predicted: predicted, frame: frame, palm: palm) }) ?? true {
                // No result, or a jump without strong support: retry without the prior and keep the result only if
                // it is consistent with the motion or well supported by the image.
                traced = tracer.traceDetailed(frame, hand: hand, prior: nil)
                if let r = traced, !supported(r, predicted: predicted, frame: frame, palm: palm) { traced = nil }
            }
        }
        if let r = traced {
            var estimate = r.estimate
            estimate.handIndex = index
            let tip = frame.toPixels(estimate.position)
            record(tip, at: t)
            context.recordAccepted(estimate.position, at: t, handIndex: index)
            // Where the grip lies relative to the hand (to recover from landmark glitches).
            gripOffset = HandMetrics.anchor(hand, imageSize: size).map { grip - $0 }
            heldFrames = 0
            lengths.append(r.length / palm)
            if lengths.count > Self.historyLength { lengths.removeFirst() }
            if let guess = PenGeometry.directionGuess(hand, grip: grip, imageSize: size) {
                let dir = (tip - grip).normalized
                angleOffsets.append(atan2(guess.cross(dir), guess.dot(dir)))
                if angleOffsets.count > Self.historyLength { angleOffsets.removeFirst() }
            }
            lastAxis = estimate.axis
            return estimate
        }
        // No acceptable trace: hold the last accepted tip for a few frames while it is recent (the motion history
        // is kept, so the jump gate still applies next frame and expires with `maxPredictionAge`).
        if heldFrames < Self.maxHoldFrames, let last = history.last, t >= last.time,
            t - last.time <= Self.maxPredictionAge
        {
            heldFrames += 1
            return PenTipEstimate(
                position: frame.toNormalized(last.position), confidence: 0.3, source: .gripExtrapolation,
                axis: lastAxis, handIndex: index)
        }
        // Real frames: landmark geometry is too far off to extrapolate from.
        if skin { return nil }
        return extrapolate(frame, hand: hand, index: index, grip: grip, palm: palm)
    }

    /// Skin-exit (real frame) trace with a strict motion gate: the grip check's trace of this frame when it lies
    /// within `maxSkinJumpPalms` of the prediction, else a trace guided by the prediction. A tip beyond the gate
    /// (another structure, or the pen after a fast move) is only accepted once the next frame's trace confirms it
    /// within `confirmPalms` and it keeps the pen's recent length; until then nothing is accepted.
    private mutating func gatedRealTrace(
        _ frame: FrameInput, hand: HandObservation, index: Int, palm: Double, tracer: PenTraceDetector,
        prior: PenTipEstimate?
    ) -> PenTraceDetector.Result? {
        let t = frame.timestamp
        let predicted = prior.map { frame.toPixels($0.position) }
        func within(_ r: PenTraceDetector.Result) -> Bool {
            guard let predicted else { return true }
            return frame.toPixels(r.estimate.position).distance(to: predicted) <= Self.maxSkinJumpPalms * palm
        }
        let cached = context.cachedTrace(frame, handIndex: index)
        var traced = cached
        if traced.map({ !within($0) }) ?? true {
            traced = tracer.traceDetailed(frame, hand: hand, prior: prior) ?? cached
        }
        // Vision sometimes moves the fingertip landmarks far off for a few frames (a writing hand reported as
        // pointing): when the trace from them fails while a tip is being tracked, trace once more from where the
        // grip was relative to the hand when the last tip was accepted.
        let size = frame.image.size
        if predicted != nil, traced.map({ !within($0) }) ?? true, let offset = gripOffset,
            let anchor = HandMetrics.anchor(hand, imageSize: size),
            let grip = PenGeometry.gripPoint(hand, imageSize: size),
            grip.distance(to: anchor + offset) > Self.gripGlitchPalms * palm
        {
            var steady = hand
            let location = (anchor + offset) / size
            steady.joints[.thumbTip] = JointPoint(location: location, confidence: 1)
            steady.joints[.indexTip] = JointPoint(location: location, confidence: 1)
            if let r = tracer.traceDetailed(frame, hand: steady, prior: prior), within(r) { traced = r }
        }
        guard let r = traced else {
            pending = nil
            return nil
        }
        if within(r) {
            pending = nil
            return r
        }
        let tip = frame.toPixels(r.estimate.position)
        // A replacement keeps the pen's recent length (grip → tip): a structure far beyond the pen is no candidate.
        if lengths.count >= 3, abs(r.length / palm - Self.median(lengths)) > Self.maxLengthChangePalms {
            pending = nil
            return nil
        }
        if let p = pending, p.time == lastFrameTime, p.position.distance(to: tip) <= Self.confirmPalms * palm {
            // Confirmed on two consecutive frames: the track moves there.
            pending = nil
            forgetMotion()
            return r
        }
        pending = (tip, t)
        return nil
    }

    /// Forgets priors, recent lengths and marker statistics.
    public mutating func reset() {
        history.removeAll()
        lengths.removeAll()
        angleOffsets.removeAll()
        markerAreas.removeAll()
        lastAxis = nil
        heldFrames = 0
        gripOffset = nil
        lastFrameTime = nil
        pending = nil
        context.reset()
    }

    // MARK: - Temporal state

    /// Number of recent lengths / angle offsets / marker areas kept.
    static let historyLength = 15
    /// Predictions older than this (s) are not used.
    static let maxPredictionAge = 0.25
    /// A tip farther than this from the prediction (palm sizes) needs strong image support.
    static let maxJumpPalms = 0.5
    /// A tip beyond the skin-exit jump gate is accepted when the next frame's trace lands within this (palm sizes).
    static let confirmPalms = 0.06
    /// A tip replacing the track may differ from the median recent pen length by at most this (palm sizes).
    static let maxLengthChangePalms = 0.35
    /// Landmark grip this far (palm sizes) from where it sat relative to the hand counts as a landmark glitch.
    static let gripGlitchPalms = 0.15
    /// Most consecutive frames the last accepted tip is held when no trace is accepted.
    static let maxHoldFrames = 3
    /// With skin-exit tracing, the largest accepted jump from the prediction (palm sizes).
    static let maxSkinJumpPalms = 0.2
    /// Trace confidence counted as strong image support.
    static let strongSupport = 0.75
    /// Default extrapolated length (palm sizes) when no trace has been seen.
    static let defaultLengthPalms = 0.9

    private var history: [(position: Vec2, time: TimeInterval)] = []
    private var lengths: [Double] = []
    private var angleOffsets: [Double] = []
    private var markerAreas: [Double] = []
    private var lastAxis: Vec2?
    private var heldFrames = 0
    /// Grip point relative to the hand anchor when the last tip was accepted (pixel space).
    private var gripOffset: Vec2?
    private var lastFrameTime: TimeInterval?
    /// A tip beyond the jump gate waiting for confirmation on the next frame (pixel space).
    private var pending: (position: Vec2, time: TimeInterval)?

    private mutating func record(_ tip: Vec2, at t: TimeInterval) {
        history.append((tip, t))
        if history.count > 2 { history.removeFirst(history.count - 2) }
    }

    private mutating func forgetMotion() {
        history.removeAll()
    }

    /// Constant-velocity prediction (pixel space) for time `t`, when recent enough.
    private func prediction(at t: TimeInterval) -> Vec2? {
        guard let last = history.last, t - last.time <= Self.maxPredictionAge, t >= last.time else { return nil }
        guard history.count >= 2 else { return last.position }
        let previous = history[history.count - 2]
        let dt = last.time - previous.time
        guard dt > 1e-6 else { return last.position }
        let velocity = (last.position - previous.position) / dt
        return last.position + velocity * (t - last.time)
    }

    private func supported(_ r: PenTraceDetector.Result, predicted: Vec2, frame: FrameInput, palm: Double) -> Bool {
        let jump = frame.toPixels(r.estimate.position).distance(to: predicted)
        return jump <= Self.maxJumpPalms * palm || r.estimate.confidence >= Self.strongSupport
    }

    private func markerStability(_ area: Double) -> Double {
        guard markerAreas.count >= 3 else { return 1 }
        let typical = Self.median(markerAreas)
        guard typical > 0 else { return 1 }
        let ratio = area / typical
        return min(1, max(0.3, 1 - abs(log(ratio)) / 1.5))
    }

    private mutating func extrapolate(
        _ frame: FrameInput, hand: HandObservation, index: Int, grip: Vec2, palm: Double
    ) -> PenTipEstimate? {
        guard let guess = PenGeometry.directionGuess(hand, grip: grip, imageSize: frame.image.size) else {
            return nil
        }
        let offset = angleOffsets.isEmpty ? 0 : Self.median(angleOffsets)
        let dir = Vec2(guess.x * cos(offset) - guess.y * sin(offset), guess.x * sin(offset) + guess.y * cos(offset))
        let lengthPalms = lengths.isEmpty ? Self.defaultLengthPalms : Self.median(lengths)
        let tip = grip + dir * (lengthPalms * palm)
        forgetMotion()
        return PenTipEstimate(
            position: frame.toNormalized(tip), confidence: lengths.isEmpty ? 0.15 : 0.3, source: .gripExtrapolation,
            axis: -dir, handIndex: index)
    }

    static func median(_ values: [Double]) -> Double {
        let sorted = values.sorted()
        return sorted[sorted.count / 2]
    }
}
