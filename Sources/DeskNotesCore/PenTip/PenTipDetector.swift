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

    /// Creates a detector.
    public init(parameters: Parameters = .init()) {
        self.parameters = parameters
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

        guard let hand, let index, let palm, let grip = PenGeometry.gripPoint(hand, imageSize: size) else {
            forgetMotion()
            return nil
        }
        let priorEstimate = predicted.map {
            PenTipEstimate(position: frame.toNormalized($0), confidence: 1, source: .imageTrace)
        }
        let tracer = PenTraceDetector(
            directionPrior: parameters.directionPrior, requireSkinExit: parameters.requireSkinExit)
        var traced = tracer.traceDetailed(frame, hand: hand, prior: priorEstimate)
        if let predicted, traced.map({ !supported($0, predicted: predicted, frame: frame, palm: palm) }) ?? true {
            // No result, or a jump without strong support: retry without the prior and keep the result only if
            // it is consistent with the motion or well supported by the image — or, with skin-exit tracing, when
            // both searches found the same tip (the motion history is what was wrong).
            let guided = traced
            traced = tracer.traceDetailed(frame, hand: hand, prior: nil)
            if let r = traced, !supported(r, predicted: predicted, frame: frame, palm: palm) {
                let agree =
                    guided.map {
                        frame.toPixels($0.estimate.position).distance(to: frame.toPixels(r.estimate.position))
                            <= Self.agreementPalms * palm
                    } ?? false
                if !(parameters.requireSkinExit && agree) { traced = nil }
            }
        }
        if let r = traced {
            var estimate = r.estimate
            estimate.handIndex = index
            let tip = frame.toPixels(estimate.position)
            record(tip, at: t)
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
        if parameters.requireSkinExit && tracer.usesSkinExit(frame) {
            // Real frames: landmark geometry is too far off to extrapolate from. Hold the last traced tip for this
            // frame (when recent) or report no tip; the next frame searches without a prior.
            let held = history.last.flatMap { t - $0.time <= Self.maxPredictionAge ? $0.position : nil }
            forgetMotion()
            guard let held else { return nil }
            return PenTipEstimate(
                position: frame.toNormalized(held), confidence: 0.3, source: .gripExtrapolation, axis: lastAxis,
                handIndex: index)
        }
        return extrapolate(frame, hand: hand, index: index, grip: grip, palm: palm)
    }

    /// Forgets priors, recent lengths and marker statistics.
    public mutating func reset() {
        history.removeAll()
        lengths.removeAll()
        angleOffsets.removeAll()
        markerAreas.removeAll()
        lastAxis = nil
    }

    // MARK: - Temporal state

    /// Number of recent lengths / angle offsets / marker areas kept.
    static let historyLength = 15
    /// Predictions older than this (s) are not used.
    static let maxPredictionAge = 0.25
    /// A tip farther than this from the prediction (palm sizes) needs strong image support.
    static let maxJumpPalms = 0.5
    /// Guided and unguided traces closer than this (palm sizes) agree.
    static let agreementPalms = 0.05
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
        // Real Desk View frames (skin-exit tracing) are full of strong pen-like structures (shadow streaks,
        // finger creases, a fit that caught only part of the pen): image support never excuses a big jump there.
        if parameters.requireSkinExit { return jump <= Self.maxSkinJumpPalms * palm }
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
