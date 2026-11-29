import Foundation

/// Turns pointing hands into pan (one finger) and pinch-zoom (two fingers) navigation events.
///
/// Fingertips are smoothed with a One Euro filter in hand units (knuckle widths), then pass through a "leash"
/// dead-zone: the emitted position only moves once the smoothed position is more than the leash radius away, so
/// stationary jitter produces no events. A one-finger pan's leash is wide at rest (a multiple of the fingertip jitter
/// measured on the hand, at most `panRestDeadzoneKnuckles`) and, once the emitted position keeps moving, shrinks to
/// `panMovingDeadzoneKnuckles`, catching the rest-radius lag up over a few frames, so slow deliberate pans are neither
/// sticky nor shortened; once it clearly slows down from its earlier speed, the leash widens to the jitter again so the
/// canvas does not creep on while the pan settles. Two-finger zoom stays locked until the index–middle distance clearly
/// changed, and locks again after a long rest.
public struct GestureRecognizer: GestureRecognizing {
    /// Engagement, dead-zone and smoothing parameters.
    public struct Parameters: Sendable {
        /// Consecutive frames of the same finger configuration before a gesture engages (roles arrive already
        /// debounced by the hand-role classifier, so 1 engages on the first pointing frame).
        public var engageFrames: Int = 1
        /// Smallest leash radius in pixels, for positions and the two-finger distance (hand-relative radii below
        /// apply when larger).
        public var deadzonePixels: Double = 2.5
        /// One finger: largest leash radius at rest in hand scales (knuckle widths); landmark jitter on a still
        /// pointing hand stays inside it.
        public var panRestDeadzoneKnuckles: Double = 0.06
        /// One finger: below that cap, the rest radius is this multiple of the fingertip jitter measured on the hand
        /// (σ per axis, from second differences of its raw index tip), so a steadily tracked hand starts panning
        /// sooner.
        public var panDeadzoneJitterMultiple: Double = 2.5
        /// Weight of the newest frame in the fingertip jitter estimate (it starts at the cap).
        public var jitterSmoothing: Double = 0.1
        /// The fingertip jitter estimate outlives hand dropouts (a property of the tracking, not of one gesture), unless
        /// it was above its cap (a hand moving about, not landmark noise), and restarts after a pen grip or once no
        /// index tip was measured for this many frames.
        public var jitterStaleFrames: Int = 30
        /// One finger: leash radius while panning in hand scales …
        public var panMovingDeadzoneKnuckles: Double = 0.005
        /// … and at least this many pixels (below `deadzonePixels`: once a pan is moving, a smaller leash keeps very
        /// slow pans from stalling on jitter).
        public var minMovingDeadzonePixels: Double = 1.5
        /// One finger: the pan counts as moving once its emitted position travelled this many hand scales within
        /// `panMotionFrames` frames …
        public var panMotionKnuckles: Double = 0.04
        /// … (window, frames), or once the leash was pulled on at least `panMotionPulls` of those frames …
        public var panMotionFrames: Int = 8
        /// See `panMotionFrames`.
        public var panMotionPulls: Int = 6
        /// … and as resting again after this many consecutive frames in which the smoothed fingertip moved less than
        /// `panRestMotionFraction` × `panMotionKnuckles` within `panRestWindowFrames` frames (hysteresis and a longer
        /// window: a very slow pan keeps moving).
        public var panRestFrames: Int = 6
        /// See `panRestFrames`.
        public var panRestWindowFrames: Int = 20
        /// … or less than this multiple of the fingertip jitter σ (a still hand at high jitter is not a pan).
        public var panRestJitterMultiple: Double = 2
        /// See `panRestFrames`.
        public var panRestMotionFraction: Double = 0.5
        /// One finger: a moving pan whose smoothed fingertip moved at least this multiple of the fingertip jitter σ per
        /// frame over `panStopEarlierFrames` frames, and at least `panStopMinSpeedKnuckles` hand scales per frame …
        public var panStopSpeedJitterMultiple: Double = 0.25
        /// See `panStopSpeedJitterMultiple`.
        public var panStopMinSpeedKnuckles: Double = 0.005
        /// … and then at less than this fraction of that speed over the following `panStopRecentFrames` frames is
        /// stopping: until it rests, or its wider leash is pulled the same way on `panStopReleasePulls` consecutive
        /// frames, its leash radius is at least `panStoppingDeadzoneJitterMultiple` × σ (the fingertip jitter no longer
        /// drags the canvas on after a pan).
        public var panStopSpeedFraction: Double = 0.5
        /// See `panStopSpeedFraction`.
        public var panStopReleasePulls: Int = 3
        /// A pan only counts as stopping once it moved less than this multiple of the jitter σ over the last
        /// `panStopRecentFrames` frames (a pan that merely slows down keeps its narrow leash) …
        public var panStopRecentJitterMultiple: Double = 1.5
        /// … and carries on again only once it moved at least this multiple of σ over them.
        public var panStopReleaseJitterMultiple: Double = 2
        /// See `panStopSpeedFraction`.
        public var panStopEarlierFrames: Int = 20
        /// … and over which it also travelled at least this multiple of the rest threshold (see `panRestFrames`; a
        /// very slow pan is never stopping).
        public var panStopEarlierRestMultiple: Double = 2
        /// See `panStopSpeedFraction`.
        public var panStopRecentFrames: Int = 10
        /// See `panStopSpeedFraction`.
        public var panStoppingDeadzoneJitterMultiple: Double = 1.5
        /// One finger: a pan engages with the moving radius (still resting) when its raw fingertip travelled this many
        /// hand scales over the warm-up frames.
        public var panWarmUpMotionKnuckles: Double = 0.04
        /// … and at least this multiple of the fingertip jitter σ.
        public var panWarmUpJitterMultiple: Double = 2
        /// One finger: per frame, the leash radius shrinks by this fraction of the rest radius while moving (the
        /// rest-radius lag is caught up over a few frames) …
        public var panCatchUpRate: Double = 0.35
        /// … and grows back by this fraction while resting.
        public var panRestoreRate: Double = 0.1
        /// One Euro minimum cutoff (Hz) for fingertip smoothing.
        public var smoothingMinCutoff: Double = 0.7
        /// One Euro speed coefficient (per hand scale/second) for fingertip smoothing.
        public var smoothingBetaKnuckles: Double = 3.4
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
        /// Two fingers: no zoom until their distance differs by this fraction from its reference (the change also
        /// bounds the re-lock band). A steadily tracked hand uses a smaller change, down to `minPinchZoomChangeFloor`:
        /// `pinchZoomJitterMultiple` × the running average's expected jitter, from the hand's measured fingertip jitter.
        public var minPinchZoomChange: Double = 0.08
        /// See `minPinchZoomChange`.
        public var minPinchZoomChangeFloor: Double = 0.04
        /// See `minPinchZoomChange`.
        public var pinchZoomJitterMultiple: Double = 5
        /// Two fingers: a reference from a young running average (few two-finger samples, e.g. right after a pointing
        /// hand turned into a spread) jitters more than a settled one; the zoom change widens with it, up to this
        /// multiple of `minPinchZoomChange`.
        public var maxYoungZoomChangeFactor: Double = 2
        /// Two fingers: index–middle distances from at most this many frames before engaging seed the zoom reference …
        public var pinchBackdateFrames: Int = 4
        /// … and how many of the oldest of them seed it (the rest are the frames the role switch itself took).
        public var pinchBackdateSamples: Int = 2
        /// Two fingers: weight of the newest frame in the lone hand's running index–middle distance average.
        public var pinchAverageWeight: Double = 0.2
        /// Two fingers: samples a zoom reference needs (running-average frames to seed it, reference samples before
        /// a change can count).
        public var minPinchReferenceSamples: Int = 3
        /// Two fingers: consecutive frames the `minPinchZoomChange` change must persist before zoom starts (backdated
        /// frames from the role switch count when they already show it).
        public var minPinchZoomFrames: Int = 2
        /// Two fingers, onset: during the first this many frames of a two-finger gesture, a quick spread or pinch
        /// seen in the raw index–middle distances unlocks zoom at once …
        public var pinchOnsetFrames: Int = 3
        /// … when the latest at least this many raw distances change monotonically …
        public var pinchOnsetRunSamples: Int = 5
        /// … and the mean of its newest two differs by at least this fraction from the mean of its first two.
        public var pinchOnsetChange: Double = 0.25
        /// Two fingers: once zoom is unlocked, it locks again after the distance stayed within `minPinchZoomChange` of
        /// its median for this many consecutive frames without a trend (a long rest at high jitter does not drift). It
        /// unlocks again, from the zoom already reached, once the distance moves `minPinchZoomChange` from that median.
        public var pinchRelockFrames: Int = 10
        /// Two fingers: once re-locked, zoom unlocks again only after the distance differs from the rest's median by
        /// the zoom change, within `pinchRelockTrendMemoryFrames` frames of a trend the same way (`pinchRelockMaxTrend`),
        /// for this many consecutive frames …
        public var pinchRelockUnlockFrames: Int = 3
        /// … or this many when it turns back from the last zoom (see `updateZoomLock`).
        public var pinchRelockReverseFrames: Int = 10
        /// See `pinchRelockUnlockFrames`.
        public var pinchRelockTrendMemoryFrames: Int = 20
        /// Two fingers: no re-lock while the mean of the newer half of those frames differs from the older half's by
        /// this fraction or more (a slow spread is still a zoom); while locked, such trending distances are not added
        /// to the reference.
        public var pinchRelockMaxTrend: Double = 0.02
        /// Two fingers: a zoom event changes the scale by at most this fraction (a catch-up from the reference is
        /// spread over several frames).
        public var maxZoomStep: Double = 0.06
        /// Two fingers: zoom stays locked for this many frames after a pen grip was seen, its reference following the
        /// distance meanwhile (a hand letting go of the pen parts its fingers; writing must never navigate).
        public var penGripZoomCooldownFrames: Int = 15
        /// … and after it, while the smoothed distances still trend (`pinchRelockMaxTrend`: fingers that parted late in
        /// the cooldown, followed by a lagging average), up to this many frames after the pen grip.
        public var penGripZoomSettleFrames: Int = 30
        /// The lone hand's running index–middle distance average restarts when its last sample is older than this many
        /// frames (a fingertip dropout on a hand that stays in view).
        public var pairStaleFrames: Int = 5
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
        /// Weight of the newest measurement in the smoothed hand scale.
        public var scaleSmoothing: Double = 0.2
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
    /// Consecutive locked frames whose distance differed from the reference by at least `minPinchZoomChange`.
    private var unlockStreak = 0
    /// Zoom reference frozen at the start of the current `unlockStreak` run.
    private var streakReference: Double?
    /// Frames emitted since the two-finger gesture engaged, and when it engaged.
    private var pinchFrames = 0
    private var pinchEngageTime: TimeInterval = 0
    /// Re-lock: recent smoothed distances while unlocked (oldest first), and the frozen reference while re-locked
    /// (nil when not re-locked).
    private var relockWindow: [Double] = []
    private var relockReference: Double?
    /// Frames since the re-locked distances last trended the way they now differ from the frozen reference.
    private var relockTrendFrames = Int.max / 2
    /// Recent smoothed distances while locked (oldest first), to keep a trend out of the reference.
    private var lockTrendWindow: [Double] = []
    /// Whether the pen-grip cooldown is still extended because the distances kept trending since it ran.
    private var penSettling = false
    /// One-finger leash: current radius (pixels; nil = the rest radius), whether the pan is moving, recent emitted
    /// and smoothed positions (oldest first), and consecutive slow frames while moving.
    private var panRadius: Double?
    private var panMoving = false
    private var anchorTrail: [Vec2] = []
    private var pointTrail: [Vec2] = []
    private var panSlowFrames = 0
    /// Whether the moving pan is stopping (see `panStopSpeedFraction`), and whether it just stopped stopping (its leash
    /// then narrows at the restore rate).
    private var panStopping = false
    private var panStopReleased = false
    /// The stopping leash radius fixed when the pan began stopping (pixels; the jitter estimate may sink meanwhile).
    private var panStopRadius = 0.0
    /// Whether the last pan warm-up saw the fingertip travelling (the pan then starts with the moving radius).
    private var warmedUpMoving = false
    /// Last time a one-finger pan was moving: a pan that resumes soon after (e.g. it ended on a dropout during a
    /// sweep) starts with the moving leash.
    private var lastPanMotionTime: TimeInterval?
    /// Frames since a pen grip was last seen (`Int.max`: none yet).
    private var framesSincePenGrip = Int.max
    /// What the lone hand reported recently (see `recordLoneHand`).
    private var lone = LoneHandHistory()
    /// The tracked index tip's jitter (see `updateTipJitter`).
    private var jitter = TipJitter()
    /// Hand scale (pixels) the filters work in, fixed when they were reset.
    private var filterScale: Double
    /// Accepted raw fingertips (pixel space), their velocities (pixels/second), time and contributing hand count.
    private var lastTips: [Vec2] = []
    private var lastVelocities: [Vec2] = []
    private var lastTipTime: TimeInterval?
    private var lastHandCount = 0
    /// Rejected far-away tips of the current run of outlier frames.
    private var outlierTips: [Vec2] = []
    private var outlierCount = 0
    /// Smoothed measured hand scale (knuckle width, pixels), and whether one was measured yet.
    private var lastScale: Double
    private var scaleMeasured = false

    private struct Pointers {
        var tips: [Vec2] = []
        var handCount = 0
        var scale: Double?
    }

    /// Recent observations of a lone hand (exactly one hand in view, no pen grip), oldest first. They belong to the
    /// hand, not to a gesture: cleared on any frame without that hand, and only read within `pinchBackdateFrames`.
    private struct LoneHandHistory {
        /// Running average (pixels) of the index–middle tip distance, its sample count and last sample time.
        var pairAverage: Double?
        var pairAverageCount = 0
        var pairAverageTime: TimeInterval?
        /// Settled running averages (pixels), for the zoom reference.
        var averages: [(time: TimeInterval, distance: Double)] = []
        /// Raw index–middle tip distances (pixels), for the zoom onset.
        var pairs: [(time: TimeInterval, distance: Double)] = []
        /// Raw index tips (pixel space), to warm the pan filter up when a pan engages.
        var tips: [(time: TimeInterval, tip: Vec2)] = []
    }

    /// Estimated index-tip jitter variance per axis (pixels²; nil until measured), its sample count, the time of its
    /// last measured tip, the cap (pixels²) it started from, and whether the hand was just reacquired (the estimate then
    /// stands for at least the cap until a new sample).
    private struct TipJitter {
        var variance: Double?
        var samples = 0
        var time: TimeInterval?
        var cap = Double.infinity
        var reacquiring = false
    }

    /// Creates an idle recognizer.
    public init(parameters: Parameters = .init()) {
        self.parameters = parameters
        lastScale = parameters.fallbackScalePixels
        filterScale = parameters.fallbackScalePixels
        pointFilter = OneEuroFilter2D(
            minCutoff: parameters.smoothingMinCutoff, beta: parameters.smoothingBetaKnuckles,
            derivativeCutoff: parameters.smoothingDerivativeCutoff)
        distanceFilter = OneEuroFilter(
            minCutoff: parameters.smoothingMinCutoff, beta: parameters.smoothingBetaKnuckles,
            derivativeCutoff: parameters.smoothingDerivativeCutoff)
    }

    /// Processes one frame; `roles` parallels `frame.hands`.
    public mutating func update(_ frame: FrameInput, roles: [HandRole], mapping: any DeskMapping) -> [NavigationEvent] {
        recordLoneHand(frame, roles: roles)
        if framesSincePenGrip < Int.max { framesSincePenGrip += 1 }
        return process(frame, roles: roles, mapping: mapping)
    }

    private mutating func process(_ frame: FrameInput, roles: [HandRole], mapping: any DeskMapping)
        -> [NavigationEvent]
    {
        // Writing must never navigate.
        if roles.contains(.penGrip) {
            let wasEngaged = engaged != nil
            reset()
            framesSincePenGrip = 0
            return wasEngaged ? [.ended] : []
        }

        let t = frame.timestamp
        let pointers = pointerTips(frame, roles: roles)
        if let scale = pointers.scale {
            // Knuckle widths from jittery landmarks vary by several percent per frame: smooth them, so hand-relative
            // radii and gates hold still.
            lastScale = scaleMeasured ? lastScale + (scale - lastScale) * parameters.scaleSmoothing : scale
            scaleMeasured = true
        }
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
            if pendingCount == 1 { warmUp(mode, tips: tips, at: t) }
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
                warmUp(current, tips: tips, at: t)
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
                warmUp(mode, tips: tips, at: t)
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
            // The lone-hand history belongs to the hand, not the gesture: it is already cleared on any frame without
            // that hand and is only read within `pinchBackdateFrames`, so a hand that ends a pan and spreads its
            // fingers right away still zooms from where the spread began.
            let (history, sincePen, motion) = (lone, framesSincePenGrip, lastPanMotionTime)
            reset()
            (lone, framesSincePenGrip, lastPanMotionTime) = (history, sincePen, motion)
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
        lone = LoneHandHistory()
        jitter = TipJitter()
        framesSincePenGrip = Int.max
        warmedUpMoving = false
        lastPanMotionTime = nil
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
        filterScale = lastScale
    }

    /// Feeds the lone hand's index tips from just before a one-finger gesture engages (the role classifier needs a
    /// few frames to switch) into the freshly reset filter, so the leash starts from a smoothed position rather than
    /// one noisy sample. Tips farther from the current one than the outlier gate allows are skipped.
    private mutating func warmUp(_ mode: Mode, tips: [Vec2], at t: TimeInterval) {
        warmedUpMoving = false
        guard mode == .pan, tips.count == 1 else { return }
        let oldest = t - Double(parameters.pinchBackdateFrames + 1) * parameters.nominalFrameInterval
        let gatePerFrame = parameters.maxTipJumpKnuckles * lastScale
        let history = lone.tips.filter { entry in
            let frames = max((t - entry.time) / parameters.nominalFrameInterval, 1)
            return entry.time >= oldest && entry.time < t && entry.tip.distance(to: tips[0]) <= gatePerFrame * frames
        }
        guard let first = history.first else { return }
        // A fingertip already travelling when the pan engages starts with the moving radius; a resting one starts the
        // filter from the mean of the warm-up tips (a single noisy sample would make the leash drift at first).
        let travelling = max(
            parameters.panWarmUpMotionKnuckles * lastScale, parameters.panWarmUpJitterMultiple * tipSigma())
        warmedUpMoving = first.tip.distance(to: tips[0]) >= travelling
        if !warmedUpMoving {
            let mean = (history.reduce(Vec2.zero) { $0 + $1.tip } + tips[0]) / Double(history.count + 1)
            _ = pointFilter.filter(mean / filterScale, at: first.time - parameters.nominalFrameInterval)
        }
        for entry in history { _ = pointFilter.filter(entry.tip / filterScale, at: entry.time) }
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
        pinchFrames = 0
        pinchEngageTime = t
        relockWindow = []
        relockReference = nil
        lockTrendWindow = []
        penSettling = false
        let resumeWindow = Double(parameters.releaseFrames + 6) * parameters.nominalFrameInterval
        let resumes = lastPanMotionTime.map { t - $0 <= resumeWindow } ?? false
        // A pan resuming right after a moving one starts moving. One whose fingertip was already travelling before it
        // engaged starts with the moving radius but resting: the leash widens back unless the pan starts moving.
        panMoving = mode == .pan && resumes
        let narrowed = panMoving || (mode == .pan && warmedUpMoving)
        panRadius = narrowed ? movingPanRadius() : nil
        warmedUpMoving = false
        anchorTrail = [point]
        pointTrail = [point]
        panSlowFrames = 0
        panStopping = false
        panStopReleased = false
        // Seed the zoom reference with the distance from just before the two-finger role was recognized (the role
        // classifier needs a few frames to switch, and users spread their fingers right then).
        unlockStreak = 0
        streakReference = nil
        lockedDistances = []
        guard mode == .pinch else { return }
        let oldest = t - Double(parameters.pinchBackdateFrames + 1) * parameters.nominalFrameInterval
        let recent = lone.averages.filter { $0.time >= oldest && $0.time <= t }.map(\.distance)
        let seeds = Array(recent.prefix(parameters.pinchBackdateSamples))
        let seedAge = lone.pairAverageCount - recent.count + 1
        lockedDistances = seeds
        // Backdated frames after the seeds that already show the change count toward the unlock persistence.
        guard seeds.count >= 2 else { return }
        let reference = seeds.sorted()[seeds.count / 2]
        var streak = 0
        for d in recent.dropFirst(seeds.count) {
            streak = abs(d / reference - 1) >= zoomChange(reference, samples: seedAge) ? streak + 1 : 0
        }
        if streak > 0 {
            unlockStreak = streak
            streakReference = reference
        }
    }

    /// Keeps a running average of the index–middle tip distance (pixels) of a lone hand that reports both tips,
    /// whatever its role, with its recent history and raw distances and index tips, so a gesture can start from just
    /// before it was recognized without trusting single noisy frames. A frame without exactly one hand (or with a pen
    /// grip) clears it, so it never outlives the hand; a frame where that hand misses a tip leaves it untouched, but
    /// an average whose last sample is older than `pairStaleFrames` restarts (with its history), and so does one that
    /// spans a one-finger pose.
    private mutating func recordLoneHand(_ frame: FrameInput, roles: [HandRole]) {
        let stale = Double(parameters.jitterStaleFrames) * parameters.nominalFrameInterval
        if let last = jitter.time, frame.timestamp - last > stale { jitter = TipJitter() }
        guard frame.hands.count == 1, !roles.contains(.penGrip) else {
            lone = LoneHandHistory()
            if let v = jitter.variance, v > jitter.cap { jitter = TipJitter() }
            // The tracking may come back noisier: until a new sample, the kept value counts for no more than the cap,
            // and then for no more than one sample, so it adapts within a few frames.
            jitter.samples = 0
            jitter.reacquiring = true
            return
        }
        let t = frame.timestamp
        let keep = max(parameters.pinchBackdateFrames, 0)
        let hand = frame.hands[0]
        let size = frame.image.size
        if let tip = HandMetrics.pixel(.indexTip, hand, size) {
            updateTipJitter(tip, at: t, scale: PointingClassifier.knuckleWidth(hand, imageSize: size) ?? lastScale)
            lone.tips.append((t, tip))
            if lone.tips.count > keep { lone.tips.removeFirst(lone.tips.count - keep) }
        }
        // A one-finger pose's index–middle distance is no zoom reference: start over once the pose changes.
        let pointing = PointingClassifier(parameters: parameters.pointing)
        if let pose = PointingClassifier.measure(hand, imageSize: size), pointing.isOneFinger(pose) {
            clearPairs()
            return
        }
        // The same lone hand with a tip missing this frame: keep what we have (entries expire by time anyway).
        guard let i = HandMetrics.pixel(.indexTip, hand, size), let m = HandMetrics.pixel(.middleTip, hand, size)
        else { return }
        let staleAfter = (Double(parameters.pairStaleFrames) + 0.5) * parameters.nominalFrameInterval
        if let last = lone.pairAverageTime, t - last > staleAfter { clearPairs() }
        let d = i.distance(to: m)
        let weight = max(parameters.pinchAverageWeight, 1 / Double(lone.pairAverageCount + 1))
        let average = lone.pairAverage.map { $0 + (d - $0) * weight } ?? d
        lone.pairAverage = average
        lone.pairAverageCount += 1
        lone.pairAverageTime = t
        lone.pairs.append((t, d))
        let keepPairs = keep + max(parameters.pinchOnsetFrames, 0) + 1
        if lone.pairs.count > keepPairs { lone.pairs.removeFirst(lone.pairs.count - keepPairs) }
        // Only a settled average may seed a zoom reference (the first frames of a new hand are single samples).
        if lone.pairAverageCount >= parameters.minPinchReferenceSamples { lone.averages.append((t, average)) }
        if lone.averages.count > keep { lone.averages.removeFirst(lone.averages.count - keep) }
    }

    /// Folds one raw index tip into the jitter estimate (`scale`: this hand's knuckle width, pixels): for white
    /// landmark noise of σ per axis, the second difference of three consecutive frames has a squared length of 12 σ²
    /// on average (smooth motion adds little). It starts at the cap's σ; a second difference beyond the outlier gate
    /// (a Vision label jump) is skipped and other single samples are clipped.
    private mutating func updateTipJitter(_ tip: Vec2, at t: TimeInterval, scale: Double) {
        jitter.time = t
        let capSigma = parameters.panRestDeadzoneKnuckles * scale / max(parameters.panDeadzoneJitterMultiple, 1e-6)
        let cap = capSigma * capSigma
        jitter.cap = cap
        let n = lone.tips.count
        let maxGap = 1.5 * parameters.nominalFrameInterval
        guard n >= 2, t - lone.tips[n - 1].time <= maxGap, lone.tips[n - 1].time - lone.tips[n - 2].time <= maxGap
        else { return }
        let second = tip - lone.tips[n - 1].tip * 2 + lone.tips[n - 2].tip
        guard second.length <= parameters.maxTipJumpKnuckles * scale else { return }
        let sample = min(second.lengthSquared / 12, 4 * cap)
        // The cap counts as half a prior sample; the first samples are averaged, later ones smoothed.
        let previous = jitter.variance ?? cap
        jitter.samples += 1
        let weight = max(parameters.jitterSmoothing, 1 / (Double(jitter.samples) + 0.5))
        jitter.variance = previous + (sample - previous) * weight
        jitter.reacquiring = false
    }

    private mutating func clearPairs() {
        lone.pairAverage = nil
        lone.pairAverageCount = 0
        lone.pairAverageTime = nil
        lone.averages = []
        lone.pairs = []
    }

    /// Zoom onset: the raw distance where a quick spread or pinch began, when the latest raw lone-hand distances
    /// (from just before the gesture engaged on) change monotonically over at least `pinchOnsetRunSamples` samples
    /// and the mean of the newest two differs from the mean of the run's first two by at least `pinchOnsetChange`.
    private func onsetReference() -> Double? {
        let oldest = pinchEngageTime - Double(parameters.pinchBackdateFrames + 1) * parameters.nominalFrameInterval
        let samples = lone.pairs.filter { $0.time >= oldest }.map(\.distance)
        let n = samples.count
        guard n >= max(parameters.pinchOnsetRunSamples, 3) else { return nil }
        let direction: Double = samples[n - 1] >= samples[n - 2] ? 1 : -1
        var start = n - 1
        while start > 0, (samples[start] - samples[start - 1]) * direction >= 0 { start -= 1 }
        guard n - start >= max(parameters.pinchOnsetRunSamples, 3) else { return nil }
        let first = (samples[start] + samples[start + 1]) / 2
        let recent = (samples[n - 1] + samples[n - 2]) / 2
        guard first > 0 else { return nil }
        let change = (recent / first - 1) * direction
        return change >= parameters.pinchOnsetChange ? samples[start] : nil
    }

    /// Smoothed control point (single tip, or two-finger midpoint) and two-finger distance, pixel space.
    /// Filtering runs in hand units (`filterScale` pixels), so the speed-adaptive smoothing is hand-relative.
    private mutating func filtered(_ tips: [Vec2], at t: TimeInterval) -> (Vec2, Double) {
        let k = filterScale
        if tips.count == 2 {
            let mid = (tips[0] + tips[1]) / 2
            let point = pointFilter.filter(mid / k, at: t) * k
            return (point, distanceFilter.filter(tips[0].distance(to: tips[1]) / k, at: t) * k)
        }
        return (pointFilter.filter(tips[0] / k, at: t) * k, 0)
    }

    private mutating func emit(point: Vec2, distance: Double, mode: Mode, mapping: any DeskMapping, imageSize: Vec2)
        -> [NavigationEvent]
    {
        var events: [NavigationEvent] = []
        var r = parameters.deadzonePixels

        if mode == .pan {
            r = panLeashRadius(point: point)
        } else {
            // Two-finger engage thresholds (hand-relative): landmark jitter on a resting spread hand must neither zoom
            // nor pan. Zoom starts once the distance differs by `minPinchZoomChange` from its reference (zoom is then
            // measured from that reference) and locks again after a long rest; pan starts once the midpoint moved
            // `minPinchPanKnuckles` (re-anchored there, no jump).
            r = max(r, parameters.pinchDeadzoneKnuckles * lastScale)
            pinchFrames += 1
            if distance.isFinite, distance > 0 {
                if pinchZoomUnlocked {
                    updateRelock(distance: distance)
                } else {
                    updateZoomLock(distance: distance)
                }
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
                let maxStep = 1 + max(parameters.maxZoomStep, 0)
                let upper = min(parameters.maxScale, maxStep)
                let lower = max(parameters.minScale, 1 / maxStep)
                let scale = min(max(target / anchorDistance, lower), upper)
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
        if mode == .pan {
            notePanAnchor()
            if panMoving { lastPanMotionTime = lastTipTime }
        }
        return events
    }

    /// One-finger leash radius (pixels) for this frame: the rest radius, shrinking toward the moving radius while the
    /// pan is moving and growing back once the fingertip has been slow for `panRestFrames` frames.
    private mutating func panLeashRadius(point: Vec2) -> Double {
        let moving = movingPanRadius()
        let rest = restPanRadius()
        let window = max(parameters.panRestWindowFrames, 1)
        let keep = max(window, parameters.panStopRecentFrames + parameters.panStopEarlierFrames) + 1
        pointTrail.append(point)
        if pointTrail.count > keep { pointTrail.removeFirst(pointTrail.count - keep) }
        let c = pointTrail.count
        let sigma = tipSigma()
        // Slower than a fraction of the motion threshold, and than the hand's jitter allows telling apart.
        let slow = max(
            parameters.panRestMotionFraction * parameters.panMotionKnuckles * lastScale,
            parameters.panRestJitterMultiple * sigma)
        let travelled = c > window ? pointTrail[c - 1 - window].distance(to: point) : Double.infinity
        if panMoving {
            panSlowFrames = travelled < slow ? panSlowFrames + 1 : 0
            if panSlowFrames >= parameters.panRestFrames { panMoving = false }
        }
        updatePanStopping(sigma: sigma, restThreshold: slow)
        if !panMoving {
            panStopping = false
            panStopReleased = false
        }
        var floor = moving
        if panStopping {
            floor = max(moving, panStopRadius, parameters.panStoppingDeadzoneJitterMultiple * sigma)
        }
        let current = panRadius ?? rest
        let shrink = panStopReleased ? parameters.panRestoreRate : parameters.panCatchUpRate
        let radius =
            panMoving
            ? max(floor, current - shrink * rest)
            : min(rest, current + parameters.panRestoreRate * rest)
        if radius <= moving { panStopReleased = false }
        panRadius = radius
        return radius
    }

    /// A pan that clearly slowed down to about the jitter's level from its earlier speed is stopping: until it rests
    /// (which takes the long rest window) or carries on, its leash widens to the jitter, so the canvas does not creep
    /// on. It carries on once its wider leash is pulled the same way on `panStopReleasePulls` consecutive frames while
    /// the fingertip clearly travels.
    private mutating func updatePanStopping(sigma: Double, restThreshold: Double) {
        let c = pointTrail.count
        let recentFrames = max(parameters.panStopRecentFrames, 1)
        let earlierFrames = max(parameters.panStopEarlierFrames, 1)
        guard panMoving, c > recentFrames + earlierFrames else { return }
        let recent = pointTrail[c - 1].distance(to: pointTrail[c - 1 - recentFrames])
        let earlier = pointTrail[c - 1 - recentFrames].distance(to: pointTrail[c - 1 - recentFrames - earlierFrames])
        let recentSpeed = recent / Double(recentFrames)
        let earlierSpeed = earlier / Double(earlierFrames)
        if !panStopping {
            let minSpeed = max(
                parameters.panStopSpeedJitterMultiple * sigma,
                parameters.panStopMinSpeedKnuckles * lastScale)
            let wasFast = earlierSpeed >= minSpeed && earlier >= parameters.panStopEarlierRestMultiple * restThreshold
            let slowedDown = recentSpeed < parameters.panStopSpeedFraction * earlierSpeed
            let nearJitter = recent < parameters.panStopRecentJitterMultiple * sigma
            if wasFast, slowedDown, nearJitter {
                panStopping = true
                panStopReleased = false
                panStopRadius = parameters.panStoppingDeadzoneJitterMultiple * sigma
            }
            return
        }
        // Only real motion drags the wide leash on several frames in a row the same way and travels well beyond what
        // the jitter does; the leash then narrows again gradually instead of releasing its lag at once.
        let travels = recent >= parameters.panStopReleaseJitterMultiple * sigma
        if consistentPulls() >= parameters.panStopReleasePulls, travels {
            panStopping = false
            panStopReleased = true
        }
    }

    /// Consecutive most recent frames on which the emitted pan position moved, each step in the same general direction
    /// as the one before.
    private func consistentPulls() -> Int {
        var count = 0
        var k = anchorTrail.count - 1
        while k >= 1 {
            let step = anchorTrail[k] - anchorTrail[k - 1]
            guard step.length > 1e-9 else { break }
            if count > 0 {
                let later = anchorTrail[k + 1] - anchorTrail[k]
                guard later.dot(step) > 0 else { break }
            }
            count += 1
            k -= 1
        }
        return count
    }

    /// Estimated fingertip jitter σ per axis (pixels); the cap's σ until measured.
    private func tipSigma() -> Double {
        let capSigma = parameters.panRestDeadzoneKnuckles * lastScale / max(parameters.panDeadzoneJitterMultiple, 1e-6)
        guard let variance = jitter.variance else { return capSigma }
        return jitter.reacquiring ? max(variance.squareRoot(), capSigma) : variance.squareRoot()
    }

    /// One-finger leash radius (pixels) at rest: a multiple of the fingertip jitter, between the moving radius and the
    /// hand-relative cap.
    private func restPanRadius() -> Double {
        let cap = max(parameters.deadzonePixels, parameters.panRestDeadzoneKnuckles * lastScale)
        return min(max(tipSigma() * parameters.panDeadzoneJitterMultiple, movingPanRadius()), cap)
    }

    /// One-finger leash radius (pixels) while moving: hand-relative, at least `minMovingDeadzonePixels`.
    private func movingPanRadius() -> Double {
        max(parameters.minMovingDeadzonePixels, parameters.panMovingDeadzoneKnuckles * lastScale)
    }

    /// Records the emitted one-finger position; a resting pan starts moving once it travelled `panMotionKnuckles`
    /// within `panMotionFrames` frames (jitter inside the rest radius never moves it).
    private mutating func notePanAnchor() {
        let window = max(parameters.panMotionFrames, 1)
        anchorTrail.append(anchorPoint)
        if anchorTrail.count > window + 1 { anchorTrail.removeFirst(anchorTrail.count - window - 1) }
        guard !panMoving else { return }
        // A resting leash is only pulled by real motion (jitter stays inside it): a fingertip that keeps pulling it
        // on most recent frames is a slow pan, even before it covered `panMotionKnuckles`.
        let pulls = zip(anchorTrail, anchorTrail.dropFirst()).filter { $0.distance(to: $1) > 1e-9 }.count
        let net = anchorTrail[0].distance(to: anchorPoint)
        // Pulls only mean motion against the full rest radius (not while a narrowed start widens back).
        let fullRadius = (panRadius ?? .infinity) >= 0.9 * restPanRadius()
        let slowPan =
            fullRadius && pulls >= parameters.panMotionPulls
            && net >= parameters.panMovingDeadzoneKnuckles * lastScale
        if net >= parameters.panMotionKnuckles * lastScale || slowPan {
            panMoving = true
            panSlowFrames = 0
        }
    }

    /// Locked two-finger zoom: compares a smoothed distance (the lone hand's running average, else the filtered one)
    /// with the median of those since (just before) engaging; during a run of moved frames the reference stays where
    /// the run began, so a spread in progress cannot drag it along. Early in the gesture a quick monotonic spread in
    /// the raw distances unlocks at once (see `onsetReference`).
    private mutating func updateZoomLock(distance: Double) {
        let afterWriting = framesSincePenGrip <= parameters.penGripZoomCooldownFrames
        let n = max(parameters.pinchRelockFrames, 2)
        let current = lone.pairAverage ?? distance
        // A slow spread must not drag its own reference along: while the recent distances trend, they are not added.
        lockTrendWindow.append(current)
        if lockTrendWindow.count > n { lockTrendWindow.removeFirst(lockTrendWindow.count - n) }
        let trending = lockTrendWindow.count == n && trends(lockTrendWindow)
        // Only a trend still running when the cooldown ends extends it (a fresh spread after the hand settled zooms).
        let withinSettle = framesSincePenGrip <= parameters.penGripZoomSettleFrames
        penSettling = afterWriting || (penSettling && trending && withinSettle)
        let settling = penSettling
        if !settling, pinchFrames <= parameters.pinchOnsetFrames, let start = onsetReference() {
            pinchZoomUnlocked = true
            anchorDistance = start
            return
        }
        if let frozen = relockReference {
            // Re-locked after a rest: compare with that rest's median. Only a deliberate motion unlocks: the change
            // must have trended that way recently and persist for `pinchRelockUnlockFrames` frames, or
            // `pinchRelockReverseFrames` when it turns back (a long rest at high jitter wanders, but rarely that long).
            let change = current / frozen - 1
            let large = abs(change) >= zoomChange(frozen, samples: nil)
            let sameWay = trending && trend(lockTrendWindow) * change > 0
            relockTrendFrames = sameWay ? 0 : relockTrendFrames + 1
            let moved = large && relockTrendFrames <= max(parameters.pinchRelockTrendMemoryFrames, 0)
            unlockStreak = moved ? unlockStreak + 1 : 0
            // A motion that carries on the last one resumes from the leash as it was (nothing is lost). One that
            // turns back (pinching after a spread) restarts the leash from the rest's median, on its edge behind the
            // new motion, instead of first crossing it from the edge the earlier motion left it on; that releases
            // the whole change at once, so it must persist longer.
            let carriesOn = change > 0 ? anchorDistance < frozen : anchorDistance > frozen
            let needed = carriesOn ? parameters.pinchRelockUnlockFrames : parameters.pinchRelockReverseFrames
            if unlockStreak >= max(1, needed) {
                pinchZoomUnlocked = true
                let r = max(parameters.deadzonePixels, parameters.pinchDeadzoneKnuckles * lastScale)
                if !carriesOn { anchorDistance = change > 0 ? frozen - r : frozen + r }
                relockReference = nil
                unlockStreak = 0
            }
            return
        }
        if settling {
            // A hand letting go of the pen parts its fingers: whatever it does meanwhile (and until its distances
            // settle) is no zoom reference.
            lockedDistances = [current]
            unlockStreak = 0
            streakReference = nil
            anchorDistance = current
            return
        }
        if lockedDistances.isEmpty { lockedDistances.append(current) }
        let sorted = lockedDistances.sorted()
        let reference = streakReference ?? sorted[sorted.count / 2]
        anchorDistance = reference
        let supported = lockedDistances.count + 1 >= parameters.minPinchReferenceSamples
        // The median reference is about as old as the running average was half the locked frames ago.
        let age: Int? = lone.pairAverage == nil ? nil : lone.pairAverageCount - lockedDistances.count / 2
        let moved = supported && abs(current / reference - 1) >= zoomChange(reference, samples: age)
        streakReference = moved ? reference : nil
        if !trending {
            lockedDistances.append(current)
            if lockedDistances.count > 31 { lockedDistances.removeFirst() }
        }
        // The change must persist: a noisy frame or two does not unlock zoom.
        unlockStreak = moved ? unlockStreak + 1 : 0
        if unlockStreak >= max(1, parameters.minPinchZoomFrames) { pinchZoomUnlocked = true }
    }

    /// Relative two-finger distance change that counts as a zoom at `distance` pixels (see `minPinchZoomChange`): the
    /// running average of a distance between two tips that each jitter by σ per axis jitters by about
    /// √2 σ √(w / (2 − w)) for average weight w.
    private func zoomChange(_ distance: Double, samples: Int?) -> Double {
        let sigma = tipSigma()
        let w = min(max(parameters.pinchAverageWeight, 1e-6), 1)
        let steady = w / max(2 - w, 1e-6)
        // The average starts as a plain mean: after n samples its variance is about 1/n of one sample's, until it
        // reaches the running average's steady state.
        let variance = samples.map { max(steady, 1 / Double(max($0, 1))) } ?? steady
        let young = min((variance / steady).squareRoot(), max(parameters.maxYoungZoomChangeFactor, 1))
        let averageJitter = 2.0.squareRoot() * sigma * variance.squareRoot()
        let adaptive = parameters.pinchZoomJitterMultiple * averageJitter / max(distance, 1e-6)
        return min(parameters.minPinchZoomChange * young, max(parameters.minPinchZoomChangeFloor, adaptive))
    }

    /// Whether the newer half of `window` differs in mean from the older half by `pinchRelockMaxTrend` or more.
    private func trends(_ window: [Double]) -> Bool {
        abs(trend(window)) >= parameters.pinchRelockMaxTrend
    }

    /// Relative change of the newer half of `window`'s mean over the older half's (0 when undefined).
    private func trend(_ window: [Double]) -> Double {
        let half = window.count / 2
        guard half > 0 else { return 0 }
        let older = window.prefix(half).reduce(0, +) / Double(half)
        let newer = window.suffix(window.count - half).reduce(0, +) / Double(window.count - half)
        return older > 0 ? newer / older - 1 : 0
    }

    /// Unlocked two-finger zoom: locks again once the last `pinchRelockFrames` smoothed distances all stayed within
    /// `minPinchZoomChange` of their median without a trend, the newest within half of it; that median becomes the
    /// frozen re-lock reference.
    private mutating func updateRelock(distance: Double) {
        let n = max(parameters.pinchRelockFrames, 2)
        relockWindow.append(lone.pairAverage ?? distance)
        if relockWindow.count > n { relockWindow.removeFirst(relockWindow.count - n) }
        guard relockWindow.count == n else { return }
        let median = relockWindow.sorted()[n / 2]
        let band = zoomChange(median, samples: nil)
        guard median > 0, relockWindow.allSatisfy({ abs($0 / median - 1) < band }) else {
            return
        }
        // No trend, and the newest distance near the middle (not a spread that just turned around).
        guard !trends(relockWindow), let newest = relockWindow.last, abs(newest / median - 1) < band / 2 else { return }
        pinchZoomUnlocked = false
        relockReference = median
        relockTrendFrames = Int.max / 2
        // The trend window restarts from the rest (it was not fed while unlocked).
        lockTrendWindow = relockWindow
        relockWindow = []
        unlockStreak = 0
        streakReference = nil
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
