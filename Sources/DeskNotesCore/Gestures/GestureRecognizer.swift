import Foundation

/// Turns pointing hands into pan (one finger) and pinch-zoom (two fingers) navigation events.
///
/// Fingertips are smoothed with a One Euro filter in pixel space, then pass through a "leash" dead-zone: the
/// emitted position only moves once the smoothed position is more than `deadzonePixels` away, so stationary
/// jitter produces no events while real motion is tracked with a constant, tiny lag.
public struct GestureRecognizer: GestureRecognizing {
    /// Engagement, dead-zone and smoothing parameters.
    public struct Parameters: Sendable {
        /// Consecutive frames of the same finger configuration before a gesture engages (roles arrive already
        /// debounced by the hand-role classifier, so 1 engages on the first pointing frame).
        public var engageFrames: Int = 1
        /// Leash radius in pixels for positions (and for the two-finger distance).
        public var deadzonePixels: Double = 2.5
        /// One Euro minimum cutoff (Hz) for fingertip smoothing.
        public var smoothingMinCutoff: Double = 1.0
        /// One Euro speed coefficient (per pixel/second) for fingertip smoothing.
        public var smoothingBeta: Double = 0.01
        /// One Euro derivative cutoff (Hz).
        public var smoothingDerivativeCutoff: Double = 1.0
        /// Frames the fingers may be lost (dropout, scrambled frame or another configuration) before the gesture
        /// ends.
        public var releaseFrames: Int = 6
        /// Frames a hand may be seen but not pointing (its role turned idle: a settled decision, not a dropout)
        /// before the gesture ends.
        public var idleReleaseFrames: Int = 1
        /// Consecutive frames of the other configuration (one ⇄ two fingers) before switching gesture.
        public var switchFrames: Int = 1
        /// Per-event zoom scale clamp.
        public var minScale: Double = 0.8
        /// Per-event zoom scale clamp.
        public var maxScale: Double = 1.25
        /// Two fingers: no zoom until their distance differs by this fraction from its mean since the gesture engaged.
        public var minPinchZoomChange: Double = 0.08
        /// Two fingers: index–middle distances from at most this many frames before engaging seed the zoom reference …
        public var pinchBackdateFrames: Int = 4
        /// … and how many of the oldest of them seed it (the rest are the frames the role switch itself took).
        public var pinchBackdateSamples: Int = 2
        /// Two fingers: weight of the newest frame in the lone hand's running index–middle distance average.
        public var pinchAverageWeight: Double = 0.3
        /// Two fingers: samples a zoom reference needs (running-average frames to seed it, reference samples before
        /// a change can count).
        public var minPinchReferenceSamples: Int = 3
        /// Two fingers: consecutive frames the `minPinchZoomChange` change must persist before zoom starts.
        public var minPinchZoomFrames: Int = 2
        /// Two fingers: no pan until their midpoint moved this many hand scales (knuckle widths) from where it engaged.
        public var minPinchPanKnuckles: Double = 0.1
        /// Two fingers: leash radius in hand scales (the pixel `deadzonePixels` applies when larger).
        public var pinchDeadzoneKnuckles: Double = 0.015
        /// Two fingers closer than this (pixels) produce no zoom (scale would be ill-conditioned).
        public var minPinchDistancePixels: Double = 4
        /// Outlier gate: a fingertip farther than this many hand scales (knuckle widths) per frame from its
        /// constant-velocity prediction is rejected for that frame (Vision moved the tip label to another joint).
        public var maxTipJumpKnuckles: Double = 0.2
        /// Consecutive mutually consistent outlier frames after which the far position is accepted as a new source
        /// (another finger or hand took over): the gesture re-engages there without emitting the jump.
        public var outlierFramesToAccept: Int = 3
        /// Frame interval the outlier gate is expressed for (seconds).
        public var nominalFrameInterval: Double = 1.0 / 30
        /// The outlier gate widens by half its size per frame since the last accepted one, up to this many frames.
        public var maxGateFrames: Double = 3
        /// Pointer selection (which tip a one-finger hand pans with); keep in sync with the role classifier's.
        public var pointing = PointingClassifier.Parameters()
        /// Hand scale (knuckle width) assumed until one can be measured (pixels).
        public var fallbackScalePixels: Double = 60

        /// Default parameters.
        public init() {}
    }

    private enum Mode: Equatable { case pan, pinch }

    /// Current parameters.
    public var parameters: Parameters

    private var engaged: Mode?
    private var pending: Mode?
    private var pendingCount = 0
    private var pendingMisses = 0
    private var missCount = 0
    private var idleCount = 0

    private var pointFilter: OneEuroFilter2D
    private var distanceFilter: OneEuroFilter
    /// Leash anchors (pixel space) of the emitted position and two-finger distance.
    private var anchorPoint: Vec2 = .zero
    private var anchorDistance: Double = 0
    /// Whether the engaged two-finger gesture has passed its zoom / pan engage thresholds.
    private var pinchZoomUnlocked = false
    private var pinchPanUnlocked = false
    /// Two-finger distances (pixels) while zoom is still locked, for its median reference.
    private var lockedDistances: [Double] = []
    /// Recent index–middle tip distances (pixels) of a lone hand, oldest first (see `recordPairDistance`).
    private var pairHistory: [(time: TimeInterval, distance: Double)] = []
    /// Consecutive locked frames whose distance differed from the reference by at least `minPinchZoomChange`.
    private var unlockStreak = 0
    /// Zoom reference frozen at the start of the current `unlockStreak` run.
    private var streakReference: Double?
    /// Running average (pixels) of the lone hand's index–middle tip distance, this frame included (nil when absent).
    private var pairAverage: Double?
    private var pairAverageCount = 0
    /// Accepted raw fingertips (pixel space), their velocities (pixels/second), time and contributing hand count.
    private var lastTips: [Vec2] = []
    private var lastVelocities: [Vec2] = []
    private var lastTipTime: TimeInterval?
    private var lastHandCount = 0
    /// Rejected far-away tips of the current run of outlier frames.
    private var outlierTips: [Vec2] = []
    private var outlierCount = 0
    /// Most recent measured hand scale (knuckle width, pixels).
    private var lastScale: Double

    private struct Pointers {
        var tips: [Vec2] = []
        var handCount = 0
        var scale: Double?
    }

    /// Creates an idle recognizer.
    public init(parameters: Parameters = .init()) {
        self.parameters = parameters
        lastScale = parameters.fallbackScalePixels
        pointFilter = OneEuroFilter2D(
            minCutoff: parameters.smoothingMinCutoff, beta: parameters.smoothingBeta,
            derivativeCutoff: parameters.smoothingDerivativeCutoff)
        distanceFilter = OneEuroFilter(
            minCutoff: parameters.smoothingMinCutoff, beta: parameters.smoothingBeta,
            derivativeCutoff: parameters.smoothingDerivativeCutoff)
    }

    /// Processes one frame; `roles` parallels `frame.hands`.
    public mutating func update(_ frame: FrameInput, roles: [HandRole], mapping: any DeskMapping) -> [NavigationEvent] {
        recordPairDistance(frame, roles: roles)
        return process(frame, roles: roles, mapping: mapping)
    }

    private mutating func process(_ frame: FrameInput, roles: [HandRole], mapping: any DeskMapping)
        -> [NavigationEvent]
    {
        // Writing must never navigate.
        if roles.contains(.penGrip) {
            let wasEngaged = engaged != nil
            reset()
            return wasEngaged ? [.ended] : []
        }

        let t = frame.timestamp
        let pointers = pointerTips(frame, roles: roles)
        if let scale = pointers.scale { lastScale = scale }
        let continuity = self.continuity(of: pointers, at: t)
        if continuity == .outlier {
            // A scrambled frame (Vision swapped or misplaced joints): skip it like a dropout, never emit its jump.
            return handleMiss(mode: nil, handIdle: false)
        }
        let tips = pointers.tips
        let discontinuous = continuity == .jump
        if !tips.isEmpty { accept(tips, handCount: pointers.handCount, at: t, restart: discontinuous) }
        let mode: Mode? =
            switch tips.count {
            case 1: .pan
            case 2: .pinch
            default: nil
            }

        guard let current = engaged else {
            guard let mode else {
                // A frame without pointers while engaging: tolerate a short dropout, then start over.
                pendingMisses += 1
                if pendingMisses > parameters.releaseFrames {
                    pending = nil
                    pendingCount = 0
                }
                return []
            }
            pendingMisses = 0
            if mode != pending || discontinuous {
                pending = mode
                pendingCount = 0
                resetFilters()
            }
            pendingCount += 1
            let (point, distance) = filtered(tips, at: t)
            if pendingCount >= max(1, parameters.engageFrames) {
                engage(mode, point: point, distance: distance, at: t)
            }
            return []
        }

        if mode == current {
            missCount = 0
            idleCount = 0
            pending = nil
            pendingCount = 0
            if discontinuous {
                // Different source finger/hand: restart from the current tips without emitting the jump.
                resetFilters()
                let (point, distance) = filtered(tips, at: t)
                engage(current, point: point, distance: distance, at: t)
                return []
            }
            let (point, distance) = filtered(tips, at: t)
            return emit(point: point, distance: distance, mode: current, mapping: mapping, imageSize: frame.image.size)
        }

        if let mode {
            if mode == pending {
                pendingCount += 1
            } else {
                pending = mode
                pendingCount = 1
            }
            if pendingCount >= max(1, parameters.switchFrames) {
                // Re-engage on the new configuration from the current fingertips: no jump.
                resetFilters()
                let (point, distance) = filtered(tips, at: t)
                engage(mode, point: point, distance: distance, at: t)
                return []
            }
        }
        let handIdle =
            tips.isEmpty && !frame.hands.isEmpty && !roles.contains { if case .pointing = $0 { true } else { false } }
        return handleMiss(mode: mode, handIdle: handIdle)
    }

    /// A frame without usable pointers for the engaged gesture: ends it after `releaseFrames` such frames, or after
    /// `idleReleaseFrames` frames in which a hand is visible but no longer pointing.
    private mutating func handleMiss(mode: Mode?, handIdle: Bool) -> [NavigationEvent] {
        guard engaged != nil else { return [] }
        missCount += 1
        idleCount = handIdle ? idleCount + 1 : 0
        if mode == nil {
            pending = nil
            pendingCount = 0
        }
        if missCount > parameters.releaseFrames || idleCount > parameters.idleReleaseFrames {
            // The lone-hand distance history belongs to the hand, not the gesture: it is already cleared on any
            // frame without that hand and is only read within `pinchBackdateFrames`, so a hand that ends a pan and
            // spreads its fingers right away still zooms from where the spread began.
            let (history, average, count) = (pairHistory, pairAverage, pairAverageCount)
            reset()
            (pairHistory, pairAverage, pairAverageCount) = (history, average, count)
            return [.ended]
        }
        return []
    }

    /// Forgets all gesture state (no `.ended` is emitted).
    public mutating func reset() {
        engaged = nil
        pending = nil
        pendingCount = 0
        pendingMisses = 0
        missCount = 0
        idleCount = 0
        anchorPoint = .zero
        anchorDistance = 0
        lastTips = []
        lastVelocities = []
        lastTipTime = nil
        lastHandCount = 0
        outlierTips = []
        outlierCount = 0
        pairHistory = []
        pairAverage = nil
        pairAverageCount = 0
        resetFilters()
    }

    // MARK: - Internals

    private enum Continuity { case continuous, jump, outlier }

    /// Whether this frame's pointers continue the tracked fingers.
    ///
    /// - `.jump`: the tip or contributing-hand count changed, or a far-away tip position persisted for
    ///   `outlierFramesToAccept` frames (another finger or hand took over): restart without emitting the jump.
    /// - `.outlier`: some tip is farther than `maxTipJumpKnuckles` hand scales from where its finger was predicted to
    ///   be (constant velocity), e.g. Vision put the tip label on another joint for a frame: skip the frame.
    private mutating func continuity(of pointers: Pointers, at t: TimeInterval) -> Continuity {
        let tips = pointers.tips
        guard !tips.isEmpty, !lastTips.isEmpty else { return .continuous }
        if tips.count != lastTips.count || pointers.handCount != lastHandCount {
            outlierTips = []
            outlierCount = 0
            return .jump
        }
        let dt = max(0, t - (lastTipTime ?? t))
        let frames = min(max(dt / parameters.nominalFrameInterval, 1), parameters.maxGateFrames)
        let gate = parameters.maxTipJumpKnuckles * lastScale * (1 + (frames - 1) / 2)
        let predictionTime = min(dt, parameters.nominalFrameInterval * parameters.maxGateFrames)
        var outlier = false
        for (i, tip) in tips.enumerated() {
            let velocity = i < lastVelocities.count ? lastVelocities[i] : .zero
            if tip.distance(to: lastTips[i] + velocity * predictionTime) > gate { outlier = true }
        }
        guard outlier else {
            outlierTips = []
            outlierCount = 0
            return .continuous
        }
        // Several consecutive far-away frames that agree with each other are a real change of source, not noise.
        let consistent =
            outlierTips.count == tips.count
            && zip(tips, outlierTips).allSatisfy { $0.distance(to: $1) <= parameters.maxTipJumpKnuckles * lastScale }
        outlierCount = consistent ? outlierCount + 1 : 1
        outlierTips = tips
        if outlierCount >= max(1, parameters.outlierFramesToAccept) {
            outlierTips = []
            outlierCount = 0
            return .jump
        }
        return .outlier
    }

    /// Records accepted tips (pixel space) and their velocities for the next frame's outlier gate.
    private mutating func accept(_ tips: [Vec2], handCount: Int, at t: TimeInterval, restart: Bool) {
        var velocities = [Vec2](repeating: .zero, count: tips.count)
        if !restart, tips.count == lastTips.count, let last = lastTipTime, t - last > 1e-6 {
            for i in tips.indices {
                let measured = (tips[i] - lastTips[i]) / (t - last)
                let previous = i < lastVelocities.count ? lastVelocities[i] : .zero
                velocities[i] = previous * 0.5 + measured * 0.5
            }
        }
        lastTips = tips
        lastVelocities = velocities
        lastTipTime = t
        lastHandCount = handCount
    }

    private mutating func resetFilters() {
        pointFilter.reset()
        distanceFilter.reset()
    }

    private mutating func engage(_ mode: Mode, point: Vec2, distance: Double, at t: TimeInterval) {
        engaged = mode
        pending = nil
        pendingCount = 0
        missCount = 0
        idleCount = 0
        anchorPoint = point
        anchorDistance = distance
        pinchZoomUnlocked = false
        pinchPanUnlocked = false
        // Seed the zoom reference with the distance from just before the two-finger role was recognized (the role
        // classifier needs a few frames to switch, and users spread their fingers right then).
        unlockStreak = 0
        streakReference = nil
        let oldest = t - Double(parameters.pinchBackdateFrames + 1) * parameters.nominalFrameInterval
        let recent = pairHistory.filter { $0.time >= oldest && $0.time < t }.map(\.distance)
        lockedDistances = mode == .pinch ? Array(recent.prefix(parameters.pinchBackdateSamples)) : []
    }

    /// Keeps a running average of the index–middle tip distance (pixels) of a lone hand that reports both tips,
    /// whatever its role, and its recent history, so a two-finger gesture can measure zoom from just before it was
    /// recognized without trusting single noisy frames. A frame without exactly one hand (or with a pen grip) clears
    /// it, so it never outlives the hand; a frame where that hand misses a tip leaves it untouched.
    private mutating func recordPairDistance(_ frame: FrameInput, roles: [HandRole]) {
        guard frame.hands.count == 1, !roles.contains(.penGrip) else {
            pairHistory = []
            pairAverage = nil
            pairAverageCount = 0
            return
        }
        // The same lone hand with a tip missing this frame: keep what we have (entries expire by time anyway).
        guard let i = HandMetrics.pixel(.indexTip, frame.hands[0], frame.image.size),
            let m = HandMetrics.pixel(.middleTip, frame.hands[0], frame.image.size)
        else { return }
        let d = i.distance(to: m)
        let average = pairAverage.map { $0 + (d - $0) * parameters.pinchAverageWeight } ?? d
        pairAverage = average
        pairAverageCount += 1
        // Only a settled average may seed a zoom reference (the first frames of a new hand are single samples).
        if pairAverageCount >= parameters.minPinchReferenceSamples { pairHistory.append((frame.timestamp, average)) }
        let keep = max(parameters.pinchBackdateFrames, 0)
        if pairHistory.count > keep { pairHistory.removeFirst(pairHistory.count - keep) }
    }

    /// Smoothed control point (single tip, or two-finger midpoint) and two-finger distance, pixel space.
    private mutating func filtered(_ tips: [Vec2], at t: TimeInterval) -> (Vec2, Double) {
        if tips.count == 2 {
            let mid = (tips[0] + tips[1]) / 2
            return (pointFilter.filter(mid, at: t), distanceFilter.filter(tips[0].distance(to: tips[1]), at: t))
        }
        return (pointFilter.filter(tips[0], at: t), 0)
    }

    private mutating func emit(point: Vec2, distance: Double, mode: Mode, mapping: any DeskMapping, imageSize: Vec2)
        -> [NavigationEvent]
    {
        var events: [NavigationEvent] = []
        var r = parameters.deadzonePixels

        if mode == .pinch {
            // Two-finger engage thresholds (hand-relative): landmark jitter on a resting spread hand must neither zoom
            // nor pan. Zoom starts once the distance differs by `minPinchZoomChange` from its mean since engaging
            // (zoom is then measured from that mean); pan starts once the midpoint moved `minPinchPanKnuckles`
            // (re-anchored there, no jump).
            r = max(r, parameters.pinchDeadzoneKnuckles * lastScale)
            if !pinchZoomUnlocked, distance.isFinite, distance > 0 {
                // Compare a smoothed distance (the lone hand's running average, else the filtered one) with the
                // median of those since (just before) engaging; during a run of moved frames the reference stays
                // where the run began, so a spread in progress cannot drag it along.
                let current = pairAverage ?? distance
                if lockedDistances.isEmpty { lockedDistances.append(current) }
                let sorted = lockedDistances.sorted()
                let reference = streakReference ?? sorted[sorted.count / 2]
                anchorDistance = reference
                let supported = lockedDistances.count + 1 >= parameters.minPinchReferenceSamples
                let moved = supported && abs(current / reference - 1) >= parameters.minPinchZoomChange
                streakReference = moved ? reference : nil
                lockedDistances.append(current)
                if lockedDistances.count > 31 { lockedDistances.removeFirst() }
                // The change must persist: a noisy frame or two does not unlock zoom.
                unlockStreak = moved ? unlockStreak + 1 : 0
                if unlockStreak >= max(1, parameters.minPinchZoomFrames) { pinchZoomUnlocked = true }
            }
            if !pinchPanUnlocked, point.distance(to: anchorPoint) >= parameters.minPinchPanKnuckles * lastScale {
                pinchPanUnlocked = true
                anchorPoint = point
            }
        }

        if mode == .pinch, pinchZoomUnlocked, distance.isFinite, anchorDistance >= parameters.minPinchDistancePixels,
            distance >= parameters.minPinchDistancePixels
        {
            let gap = distance - anchorDistance
            if abs(gap) > r {
                let target = distance - (gap > 0 ? r : -r)
                let scale = min(max(target / anchorDistance, parameters.minScale), parameters.maxScale)
                let anchor = mapping.deskPoint(fromImage: point / imageSize)
                if scale.isFinite, anchor.x.isFinite, anchor.y.isFinite {
                    anchorDistance *= scale
                    events.append(.zoom(scale: scale, anchor: anchor))
                }
            }
        } else if mode == .pinch, pinchZoomUnlocked, distance.isFinite {
            // Distance too small to define a ratio: track it without zooming.
            anchorDistance = distance
        }

        let offset = point - anchorPoint
        let len = offset.length
        if mode == .pan || pinchPanUnlocked, len > r, point.x.isFinite, point.y.isFinite {
            let next = anchorPoint + offset * ((len - r) / len)
            let delta =
                mapping.deskPoint(fromImage: next / imageSize) - mapping.deskPoint(fromImage: anchorPoint / imageSize)
            if delta.x.isFinite, delta.y.isFinite {
                anchorPoint = next
                events.append(.pan(delta: delta))
            }
        }
        return events
    }

    /// Fingertips (pixel space) of all pointing hands, ordered by hand then finger, with the hands' mean scale
    /// (knuckle width) when measurable. One-finger hands contribute their leading tip (see `PointingClassifier`).
    private func pointerTips(_ frame: FrameInput, roles: [HandRole]) -> Pointers {
        var out = Pointers()
        var scaleSum = 0.0
        var scaleCount = 0
        let size = frame.image.size
        let pointing = PointingClassifier(parameters: parameters.pointing)
        for (i, role) in roles.enumerated() where i < frame.hands.count {
            guard case .pointing(let fingers) = role else { continue }
            let tips = pointing.trackedTips(for: fingers, in: frame.hands[i], imageSize: size)
            guard !tips.isEmpty else { continue }
            out.tips += tips
            out.handCount += 1
            if let scale = PointingClassifier.knuckleWidth(frame.hands[i], imageSize: size) {
                scaleSum += scale
                scaleCount += 1
            }
        }
        if scaleCount > 0 { out.scale = scaleSum / Double(scaleCount) }
        return out
    }
}
