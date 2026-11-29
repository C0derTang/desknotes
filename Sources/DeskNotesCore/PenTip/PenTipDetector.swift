import Foundation

/// A pen-tip stage that reports per-frame diagnostics (e.g. which trace produced the tip). `TrackingEngine` adds them
/// to `ContactEstimate.signals`, so the debug overlay and the replay tool show them with the contact signals.
public protocol PenTipSignalReporting {
    /// Diagnostics of the last `detect` call.
    var tipSignals: [String: Double] { get }
}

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
/// mode, falling back to the plain trace restricted to pen-like results when no pen visibly leaves the fingers (see
/// `PenTraceDetector`), reusing the grip check's trace of the frame when it passes the gate; image support never
/// excuses a jump of more than `maxSkinJumpPalms` (the frames are full of pen-like structures) unless the following
/// frames confirm the new tip (one frame when its pen axis agrees with the recent axis within `maxRelockTurn`, else
/// `relockConfirmations`); landmark extrapolation is not used (landmarks are 50–150 px off on real hands). Whenever no
/// trace is accepted, the last accepted tip is held for up to `maxHoldFrames` frames while it is recent.
///
/// The direction prior (pens point away from the writer) comes from the shared `PenTraceContext`. Which path produced
/// the last tip is reported in `tipSignals` (`TrackingEngine` adds it to the contact signals for the overlay).
public struct PenTipDetector: PenTipDetecting, PenTipSignalReporting {
    /// How `detect` found its tip (`tipSignals["tipPath"]`).
    public enum TipPath: Int, Sendable, CaseIterable {
        /// No tip.
        case none = 0
        /// Skin-exit trace (the pen visibly leaves the fingers).
        case skinExit = 1
        /// Skin-exit tracing applied but found nothing; the restricted plain trace found the pen.
        case fallback = 2
        /// Plain trace (skin-exit tracing off).
        case plain = 3
        /// The last accepted tip, held.
        case held = 4
        /// Landmark extrapolation.
        case extrapolated = 5
        /// Color marker.
        case marker = 6
    }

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
        /// Whether the traced pen must emerge from skin (the fingers).
        public var requireSkinExit = true

        /// Default parameters.
        public init() {}
    }

    /// Current settings (changes take effect on the next frame).
    public var parameters: Parameters

    /// Pen-tracing state shared with the engine's pen-grip check (trace cache, skin-exit switch, direction prior).
    public let context: PenTraceContext

    /// How the last `detect` found its tip.
    public private(set) var lastPath: TipPath = .none

    /// `tipPath`: `TipPath` raw value of the last `detect`.
    public var tipSignals: [String: Double] { ["tipPath": Double(lastPath.rawValue)] }

    /// Creates a detector. Pass the `context` given to the engine's `HandRoleClassifier` so a frame's pen is traced
    /// once; by default the detector keeps its own.
    public init(parameters: Parameters = .init(), context: PenTraceContext = PenTraceContext()) {
        self.parameters = parameters
        self.context = context
    }

    /// Locates the tip in `frame` for the grip hand at `handIndex` (nil = no grip hand).
    public mutating func detect(_ frame: FrameInput, handIndex: Int?) -> PenTipEstimate? {
        let found = locate(frame, handIndex: handIndex)
        lastPath = found.map { $0.path } ?? .none
        return found?.estimate
    }

    private mutating func locate(_ frame: FrameInput, handIndex: Int?) -> (estimate: PenTipEstimate, path: TipPath)? {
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
                return (estimate, .marker)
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
        let direction = context.directionPrior(imageSize: size)
        let tracer = PenTraceDetector(directionPrior: direction, requireSkinExit: skin)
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
            traced = tracer.traceDetailed(frame, hand: hand, prior: priorEstimate, memo: context)
            if let predicted, traced.map({ !supported($0, predicted: predicted, frame: frame, palm: palm) }) ?? true {
                // No result, or a jump without strong support: retry without the prior and keep the result only if
                // it is consistent with the motion or well supported by the image.
                traced = tracer.traceDetailed(frame, hand: hand, prior: nil, memo: context)
                if let r = traced, !supported(r, predicted: predicted, frame: frame, palm: palm) { traced = nil }
            }
        }
        if let r = traced {
            var estimate = r.estimate
            estimate.handIndex = index
            let tip = frame.toPixels(estimate.position)
            record(tip, at: t)
            let anchor = HandMetrics.anchor(hand, imageSize: size)
            if let anchor { context.recordAccepted(estimate.position, anchor: anchor, palm: palm, at: t) }
            acceptedAnchor = anchor
            // Where the grip lies relative to the hand (to recover from landmark glitches).
            gripOffset = anchor.map { grip - $0 }
            heldFrames = 0
            lengths.append(r.length / palm)
            if lengths.count > Self.historyLength { lengths.removeFirst() }
            if let guess = PenGeometry.directionGuess(hand, grip: grip, imageSize: size) {
                let dir = (tip - grip).normalized
                angleOffsets.append(atan2(guess.cross(dir), guess.dot(dir)))
                if angleOffsets.count > Self.historyLength { angleOffsets.removeFirst() }
            }
            lastAxis = estimate.axis
            if let axis = estimate.axis {
                recentAxes.append(axis)
                if recentAxes.count > Self.axisHistoryLength { recentAxes.removeFirst() }
            }
            let path: TipPath = r.path == .skinExit ? .skinExit : (r.path == .fallback ? .fallback : .plain)
            return (estimate, path)
        }
        // No acceptable trace: hold the last accepted tip for a few frames while it is recent (the motion history
        // is kept, so the jump gate still applies next frame and expires with `maxPredictionAge`).
        if canHold(at: t), let last = history.last {
            heldFrames += 1
            let held = PenTipEstimate(
                position: frame.toNormalized(last.position), confidence: 0.3, source: .gripExtrapolation,
                axis: lastAxis, handIndex: index)
            return (held, .held)
        }
        // Real frames: landmark geometry is too far off to extrapolate from.
        if skin { return nil }
        return extrapolate(frame, hand: hand, index: index, grip: grip, palm: palm).map { ($0, .extrapolated) }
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
        // A tip that jumped back along the pen toward the grip further than the hand moved that way: the trace
        // stopped short (at a letter or the shadow crossing the pen); a held pen does not shorten that fast. (A fast
        // stroke toward the writer moves the hand with the tip.)
        let handShift =
            HandMetrics.anchor(hand, imageSize: frame.image.size).flatMap { a in acceptedAnchor.map { a - $0 } }
            ?? .zero
        func shortened(_ r: PenTraceDetector.Result) -> Bool {
            guard let predicted, let axis = lastAxis else { return false }
            let along = (frame.toPixels(r.estimate.position) - predicted).dot(axis) - handShift.dot(axis)
            return along > Self.maxShorteningPalms * palm
        }
        let gate = Self.maxSkinJumpPalms * palm
        func within(_ r: PenTraceDetector.Result) -> Bool {
            guard let predicted else { return true }
            let jump = frame.toPixels(r.estimate.position).distance(to: predicted)
            return jump <= gate && !shortened(r)
        }
        let cached = context.cachedTrace(frame, handIndex: index)
        var traced: PenTraceDetector.Result?
        // Grip style: a hand whose pen rarely leaves the fingers visibly (it lies on top of them, very dark or pale
        // skin) gets the fallback trace first — what the skin-exit trace finds there is mostly ink, a shadow or a
        // finger edge. The skin-exit trace (the grip check's, else one every `skinExitProbeInterval` frames or when
        // the fallback finds nothing) keeps measuring how often the pen does leave the fingers.
        framesSinceProbe += 1
        if skinExitShare < Self.minSkinExitShare {
            traced = tracer.traceDetailed(frame, hand: hand, prior: prior, fallbackOnly: true, memo: context)
            var probe = cached
            if probe == nil, traced == nil || framesSinceProbe >= Self.skinExitProbeInterval {
                probe = tracer.traceDetailed(frame, hand: hand, prior: prior, memo: context)
            }
            if let probe {
                updateSkinExitShare(probe)
                if traced.map({ !within($0) }) ?? true, within(probe) { traced = probe }
            }
        } else {
            traced = cached
            if traced.map({ !within($0) }) ?? true {
                traced = tracer.traceDetailed(frame, hand: hand, prior: prior, memo: context) ?? cached
            }
            if let r = traced { updateSkinExitShare(r) }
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
            if let r = tracer.traceDetailed(frame, hand: steady, prior: prior, memo: context), within(r) { traced = r }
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
        // A short trace (within the jump gate, back along the pen) still shows the pen's sideways motion: the tip
        // keeps its place along the pen and follows that motion until the shorter pen is confirmed.
        var corrected: PenTraceDetector.Result?
        if let predicted, let axis = lastAxis, shortened(r),
            tip.distance(to: predicted) <= gate
        {
            let lateral = axis.perpendicular * (tip - predicted).dot(axis.perpendicular)
            let carried = axis * handShift.dot(axis)
            var c = r
            c.estimate.position = frame.toNormalized(predicted + carried + lateral)
            corrected = c
        }
        if var p = pending, p.time == lastFrameTime, p.position.distance(to: tip) <= Self.confirmPalms * palm {
            p.confirmations += 1
            // A replacement whose pen axis turned away from the recent axis (another structure next to the pen), or
            // a shorter pen, needs more confirming frames than one along the pen.
            let needed = axisAgrees(r.estimate.axis) && !shortened(r) ? 1 : Self.relockConfirmations
            if p.confirmations >= needed {
                // Confirmed on consecutive frames: the track moves there.
                pending = nil
                forgetMotion()
                return r
            }
            p.position = tip
            p.time = t
            pending = p
            return corrected
        }
        pending = (tip, t, 0)
        return corrected
    }

    /// Whether the last accepted tip may still be held at `t`.
    private func canHold(at t: TimeInterval) -> Bool {
        guard heldFrames < Self.maxHoldFrames, let last = history.last else { return false }
        return t >= last.time && t - last.time <= Self.maxPredictionAge
    }

    /// Updates the share of traced frames found by the skin-exit trace with a skin-first trace result.
    private mutating func updateSkinExitShare(_ r: PenTraceDetector.Result) {
        framesSinceProbe = 0
        let hit = r.path == .skinExit ? 1.0 : 0.0
        skinExitShare += Self.skinExitShareRate * (hit - skinExitShare)
    }

    /// Whether `axis` lies within `maxRelockTurn` of the mean recent accepted axis (true without a history).
    private func axisAgrees(_ axis: Vec2?) -> Bool {
        guard let axis, !recentAxes.isEmpty else { return true }
        let mean = recentAxes.reduce(Vec2.zero, +).normalized
        guard mean != .zero else { return true }
        return axis.dot(mean) >= cos(Self.maxRelockTurn)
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
        recentAxes.removeAll()
        skinExitShare = 1
        framesSinceProbe = 0
        acceptedAnchor = nil
        lastPath = .none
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
    /// With skin-exit tracing, a tip more than this (palm sizes) back along the pen axis toward the grip from the last
    /// accepted tip, beyond the hand anchor's own motion that way, is a short trace, not pen motion: it replaces the
    /// track only after `relockConfirmations` frames.
    static let maxShorteningPalms = 0.16
    /// A replacement tip whose pen axis turned more than this (radians) from the recent axis …
    static let maxRelockTurn = 18.0 * Double.pi / 180
    /// … needs this many confirming frames after the first (one when the axis agrees).
    static let relockConfirmations = 3
    /// Number of recent accepted pen axes the re-lock check averages.
    static let axisHistoryLength = 8
    /// Below this share of traced frames found by the skin-exit trace (exponential average, rate
    /// `skinExitShareRate` per traced frame), the fallback trace is preferred.
    static let minSkinExitShare = 0.5
    static let skinExitShareRate = 0.1
    /// While the fallback trace is preferred, the skin-exit trace runs at least every this many frames.
    static let skinExitProbeInterval = 4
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
    /// A tip beyond the jump gate waiting for confirmation on the next frames (pixel space).
    private var pending: (position: Vec2, time: TimeInterval, confirmations: Int)?
    /// Pen axes (tip → grip) of recently accepted tips.
    private var recentAxes: [Vec2] = []
    /// Share of traced frames the skin-exit trace found the pen on (exponential average; starts at 1).
    private var skinExitShare = 1.0
    /// Hand anchor (pixel space) when the last tip was accepted.
    private var acceptedAnchor: Vec2?
    private var framesSinceProbe = 0

    private mutating func record(_ tip: Vec2, at t: TimeInterval) {
        history.append((tip, t))
        if history.count > 2 { history.removeFirst(history.count - 2) }
    }

    private mutating func forgetMotion() {
        history.removeAll()
        recentAxes.removeAll()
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
