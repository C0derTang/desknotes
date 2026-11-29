import Foundation

/// Per-frame orchestrator: composes the injected pipeline stages and turns `FrameInput`s into ink and navigation
/// events.
///
/// Per frame: roles → pen hand → tip → contact → ink → gestures. The pen hand is the first `.penGrip` hand whose
/// grip point (thumb-tip/index-tip midpoint) maps inside the desk region, falling back to the first `.penGrip`.
///
/// Stream guarantees (hold across `reset()` and mode changes):
/// - ink: never `.moved` without a preceding `.began`, never two `.began` without an `.ended` between them;
/// - navigation: no `.pan`/`.zoom` while a stroke is active; `.ended` is only forwarded after a `.pan`/`.zoom`
///   and is synthesized when a stroke interrupts a gesture.
///
/// Desk-region gating: a tip whose desk point lies outside `[-deskMargin, 1 + deskMargin]²` is treated as absent
/// for inking (and `smoothedTipDesk`), and a pointing hand whose fingertips map outside that region is passed to
/// the gesture stage as `.idle` (e.g. typing hands on the laptop palm rest at the top of the Desk View frame).
///
/// A stroke only begins on a frame with an in-desk tip. While a stroke is active, a missing / out-of-desk tip is
/// tolerated for `tipLossToleranceFrames` frames (no points emitted), then the engine ends the stroke itself, in
/// every `PenDownMode` (so a contact stage that keeps reporting down cannot hold a stroke open forever).
///
/// Point-of-contact back-dating (`.auto` mode only): the contact stage needs a few frames to confirm a touch.
/// The engine keeps a ring buffer of the last `ringCapacity` in-desk tip positions (raw desk space + timestamp +
/// frame number). On a down edge it resets the stroke One Euro filter and replays the buffered samples from the
/// `backdateFrames` frames before the down-edge frame, plus that frame (never reaching back to or before the frame
/// of the previous `.ended`), through it:
/// `.began` carries the oldest sample's (filtered = raw) position and timestamp, followed by `.moved` for the
/// rest. Replaying raw samples through the freshly reset filter means the stroke starts without hover lag; the
/// separate hover filter keeps running for `smoothedTipDesk`.
///
/// Ink capture (`Configuration.inkCapture`, off by default) runs after the ink stage on the same frame, with the
/// in-desk tip, the active stroke and the contact probability; its changes come out in `TrackingOutput.capturedInk`,
/// credited to strokes by ordinal (the n-th `.began` the engine emitted has ordinal n − 1).
public struct TrackingEngine {
    /// Engine tuning.
    public struct Configuration: Sendable {
        /// Who decides pen-down.
        public var penDownMode: PenDownMode = .auto
        /// One Euro parameters for the hover and stroke tip filters (desk space, seconds).
        public var tipFilter: (minCutoff: Double, beta: Double) = (1.2, 0.02)
        /// Minimum desk-space distance between consecutive emitted ink points.
        public var minInkSpacingDesk: Double = 0.0008
        /// Tolerance around the unit desk square before a tip / fingertip counts as outside the desk.
        public var deskMargin: Double = 0.02
        /// How many frames before the down-edge frame the stroke starts, in `.auto` mode (clamped to
        /// `0...ringCapacity - 1`). A debounced estimator that needs `framesToDown` consecutive above-threshold
        /// frames reports down on frame n for a touch first seen on frame n - (framesToDown - 1), so set this to
        /// `framesToDown - 1` (default 1 = `ContactEstimator.Parameters.framesToDown` default of 2).
        public var backdateFrames: Int = 1
        /// Consecutive frames an active stroke survives without an in-desk tip before the engine ends it itself.
        public var tipLossToleranceFrames: Int = 2
        /// Ink capture (the ink the camera sees, as a desk-space raster; see `InkCapture`); nil = off.
        public var inkCapture: InkCapture.Configuration?

        /// Default configuration.
        public init() {}
    }

    /// Number of frames kept in the back-dating ring buffer.
    public static let ringCapacity = 6

    /// Image → desk mapping. After recalibration, call `reset()` so an active stroke does not jump.
    public var mapping: any DeskMapping
    /// Engine tuning. Changing `tipFilter` rebuilds (and so resets) both tip filters.
    public var configuration: Configuration {
        didSet {
            if oldValue.tipFilter != configuration.tipFilter { rebuildFilters() }
        }
    }
    /// Pen-down signal for `PenDownMode.external` (ignored in other modes).
    public var externalPenDown: Bool = false

    private var roleStage: any HandRoleClassifying
    private var tipStage: any PenTipDetecting
    private var contactStage: any ContactEstimating
    private var gestureStage: any GestureRecognizing
    private let clock: @Sendable () -> Double

    private var hoverFilter: OneEuroFilter2D
    private var strokeFilter: OneEuroFilter2D
    private var ring: [TipSample] = []
    private var frameNumber = 0
    private var strokeActive = false
    private var lastInkPoint: Vec2 = .zero
    private var missingTipFrames = 0
    private var lastEndedFrame = Int.min
    private var navigationActive = false
    private var pendingInkEnd = false
    private var pendingNavigationEnd = false
    private var capture: InkCapture?
    private var activeCaptureConfiguration: InkCapture.Configuration?
    /// Strokes begun so far (the next stroke's ordinal).
    private var strokeCount = 0

    private struct TipSample {
        var point: Vec2
        var time: TimeInterval
        var frame: Int
    }

    /// Creates an engine from injected stages. `clock` returns monotonic milliseconds and is only used for
    /// `TrackingOutput.timings` (never for tracking logic, which uses `FrameInput.timestamp`).
    public init(
        roles: any HandRoleClassifying, tip: any PenTipDetecting, contact: any ContactEstimating,
        gestures: any GestureRecognizing, mapping: any DeskMapping, configuration: Configuration = .init(),
        clock: @escaping @Sendable () -> Double = { Double(DispatchTime.now().uptimeNanoseconds) / 1_000_000 }
    ) {
        self.roleStage = roles
        self.tipStage = tip
        self.contactStage = contact
        self.gestureStage = gestures
        self.mapping = mapping
        self.configuration = configuration
        self.clock = clock
        self.hoverFilter = Self.makeFilter(configuration)
        self.strokeFilter = Self.makeFilter(configuration)
    }

    /// Runs all stages on one frame and returns the resulting events.
    public mutating func process(_ frame: FrameInput) -> TrackingOutput {
        frameNumber += 1
        let t = frame.timestamp
        var output = TrackingOutput()
        if pendingInkEnd {
            output.ink.append(.ended(time: t))
            pendingInkEnd = false
        }
        if pendingNavigationEnd {
            output.navigation.append(.ended)
            pendingNavigationEnd = false
        }

        let start = clock()
        var lap = start
        func split(_ name: String, _ timings: inout [String: Double]) {
            let now = clock()
            timings[name] = now - lap
            lap = now
        }

        // Roles (one per hand), with pointing hands outside the desk demoted to idle.
        var roles = roleStage.classify(frame)
        if roles.count != frame.hands.count {
            roles = (0..<frame.hands.count).map { $0 < roles.count ? roles[$0] : .idle }
        }
        for i in roles.indices {
            if case .pointing(let fingers) = roles[i], !pointingInsideDesk(frame.hands[i], fingers: fingers) {
                roles[i] = .idle
            }
        }
        output.roles = roles
        split("roles", &output.timings)

        let gripIndices = roles.indices.filter { roles[$0] == .penGrip }
        let penIndex = gripIndices.first { gripInsideDesk(frame.hands[$0]) } ?? gripIndices.first
        let tip = tipStage.detect(frame, handIndex: penIndex)
        output.tip = tip
        split("tip", &output.timings)

        let estimate = contactStage.update(frame, tip: tip)
        output.contact = estimate
        // Tip-stage diagnostics (e.g. which trace found the tip) travel with the contact signals to the overlay.
        if let reporter = tipStage as? any PenTipSignalReporting {
            output.contact.signals.merge(reporter.tipSignals) { current, _ in current }
        }
        split("contact", &output.timings)

        let tipDesk = tip.map { mapping.deskPoint(fromImage: $0.position) }.flatMap { insideDesk($0) ? $0 : nil }
        let wantsDown: Bool
        switch configuration.penDownMode {
        case .auto: wantsDown = estimate.isDown
        // whileGripping: the visible tip is required to begin and briefly tolerated while down (see updateInk).
        case .whileGripping: wantsDown = penIndex != nil
        case .external: wantsDown = externalPenDown
        }
        output.smoothedTipDesk = tipDesk.map { hoverFilter.filter($0, at: t) }
        if let p = tipDesk {
            ring.append(TipSample(point: p, time: t, frame: frameNumber))
            if ring.count > Self.ringCapacity { ring.removeFirst(ring.count - Self.ringCapacity) }
        }
        output.ink += updateInk(wantsDown: wantsDown, tipDesk: tipDesk, time: t)
        split("ink", &output.timings)

        if let captureConfiguration = configuration.inkCapture {
            if captureConfiguration != activeCaptureConfiguration {
                capture = InkCapture(configuration: captureConfiguration)
                activeCaptureConfiguration = captureConfiguration
            }
            let pen = InkCapturePen(
                tip: tipDesk == nil ? nil : tip?.position, axis: tip?.axis, handIndex: tip?.handIndex ?? penIndex,
                down: strokeActive, probability: estimate.probability,
                strokeOrdinal: strokeActive ? strokeCount - 1 : nil, estimated: tip?.source == .gripExtrapolation)
            output.capturedInk = capture?.update(frame, mapping: mapping, pen: pen)
            split("capture", &output.timings)
        } else if capture != nil {
            capture = nil
            activeCaptureConfiguration = nil
        }

        // Gestures: while a stroke is active they see only idle hands and their events are dropped.
        let gestureRoles = strokeActive ? [HandRole](repeating: .idle, count: roles.count) : roles
        let navigation = gestureStage.update(frame, roles: gestureRoles, mapping: mapping)
        if strokeActive {
            if navigationActive {
                output.navigation.append(.ended)
                navigationActive = false
            }
        } else {
            for event in navigation {
                if event == .ended {
                    guard navigationActive else { continue }
                    navigationActive = false
                } else {
                    navigationActive = true
                }
                output.navigation.append(event)
            }
        }
        split("gestures", &output.timings)
        output.timings["total"] = lap - start
        return output
    }

    /// Forgets all temporal state (filters, back-dating buffer, and every stage via its `reset()`). Emits nothing itself:
    /// if a stroke (or gesture) was active, the next `process(_:)` starts its output with `.ended` (timestamped
    /// with that frame), so consumers always see a closed stroke.
    public mutating func reset() {
        if strokeActive { pendingInkEnd = true }
        if navigationActive { pendingNavigationEnd = true }
        strokeActive = false
        navigationActive = false
        missingTipFrames = 0
        lastEndedFrame = frameNumber
        ring.removeAll(keepingCapacity: true)
        hoverFilter.reset()
        strokeFilter.reset()
        roleStage.reset()
        tipStage.reset()
        contactStage.reset()
        gestureStage.reset()
        capture?.reset()
    }

    // MARK: - Ink

    private mutating func updateInk(wantsDown: Bool, tipDesk: Vec2?, time t: TimeInterval) -> [InkEvent] {
        if strokeActive {
            guard wantsDown else { return endStroke(at: t) }
            guard let p = tipDesk else {
                missingTipFrames += 1
                return missingTipFrames > configuration.tipLossToleranceFrames ? endStroke(at: t) : []
            }
            missingTipFrames = 0
            return emitMoved(p, at: t).map { [$0] } ?? []
        }
        guard wantsDown, tipDesk != nil else { return [] }

        let backdate =
            configuration.penDownMode == .auto
            ? min(max(configuration.backdateFrames, 0), Self.ringCapacity - 1) : 0
        let earliest = max(frameNumber - backdate, lastEndedFrame + 1)
        let samples = ring.filter { $0.frame >= earliest }
        guard let first = samples.first else { return [] }

        strokeFilter.reset()
        let began = strokeFilter.filter(first.point, at: first.time)
        strokeActive = true
        strokeCount += 1
        missingTipFrames = 0
        lastInkPoint = began
        var events: [InkEvent] = [.began(began, time: first.time)]
        for s in samples.dropFirst() {
            if let e = emitMoved(s.point, at: s.time) { events.append(e) }
        }
        return events
    }

    private mutating func emitMoved(_ p: Vec2, at t: TimeInterval) -> InkEvent? {
        let f = strokeFilter.filter(p, at: t)
        guard f.distance(to: lastInkPoint) >= configuration.minInkSpacingDesk else { return nil }
        lastInkPoint = f
        return .moved(f, time: t)
    }

    private mutating func endStroke(at t: TimeInterval) -> [InkEvent] {
        strokeActive = false
        missingTipFrames = 0
        lastEndedFrame = frameNumber
        return [.ended(time: t)]
    }

    // MARK: - Desk region

    private func insideDesk(_ p: Vec2) -> Bool {
        let m = configuration.deskMargin
        return p.x >= -m && p.x <= 1 + m && p.y >= -m && p.y <= 1 + m
    }

    /// A pointing hand counts as on the desk when the centroid of its listed fingertips maps inside the desk region.
    private func pointingInsideDesk(_ hand: HandObservation, fingers: [Finger]) -> Bool {
        var tips = fingers.compactMap { hand.point($0.tip) }
        if tips.isEmpty { tips = HandJoint.allCases.compactMap { hand.point($0) } }
        return centroidInsideDesk(tips)
    }

    /// A pen-grip hand counts as on the desk when its grip point (thumb-tip/index-tip midpoint, else whichever of
    /// the two is present, else all confident joints) maps inside the desk region.
    private func gripInsideDesk(_ hand: HandObservation) -> Bool {
        var points = [hand.point(.thumbTip), hand.point(.indexTip)].compactMap { $0 }
        if points.isEmpty { points = HandJoint.allCases.compactMap { hand.point($0) } }
        return centroidInsideDesk(points)
    }

    private func centroidInsideDesk(_ points: [Vec2]) -> Bool {
        guard !points.isEmpty else { return false }
        let centroid = points.reduce(Vec2.zero, +) / Double(points.count)
        return insideDesk(mapping.deskPoint(fromImage: centroid))
    }

    // MARK: - Filters

    private static func makeFilter(_ c: Configuration) -> OneEuroFilter2D {
        OneEuroFilter2D(minCutoff: c.tipFilter.minCutoff, beta: c.tipFilter.beta)
    }

    private mutating func rebuildFilters() {
        hoverFilter = Self.makeFilter(configuration)
        strokeFilter = Self.makeFilter(configuration)
    }
}
