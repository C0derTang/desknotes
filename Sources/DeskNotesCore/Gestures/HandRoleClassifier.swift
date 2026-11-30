import Foundation

/// Classifies each hand as pen grip / pointing / idle from landmark geometry (pen grips also from image evidence,
/// see `PenGripClassifier`), with per-hand temporal hysteresis. The pen-grip decision uses the whole hand; pointing
/// uses the index and middle fingers only, on hands that hold no pen (see `PointingTracker`).
public struct HandRoleClassifier: HandRoleClassifying {
    /// Thresholds (hand-relative, see `HandMetrics`) and hysteresis length.
    public struct Parameters: Sendable {
        /// One-finger / two-finger pointing thresholds (see `PointingClassifier`).
        public var pointing = PointingClassifier.Parameters()
        /// Pen-grip decision (landmark pinch, or image evidence of a pen leaving the fingers).
        public var penGrip = PenGripClassifier.Parameters()
        /// Frames of image evidence (`PenGripClassifier.imageGrip`) within the last `imageGripConfirmWindow` frames
        /// needed before it counts.
        public var framesToConfirmImageGrip: Int = 3
        /// Frames over which `framesToConfirmImageGrip` frames of evidence are counted (two dropped traces do not
        /// restart the count).
        public var imageGripConfirmWindow: Int = 5
        /// An image-evidence pen grip is re-checked in the image every this many frames.
        public var imageGripRecheckInterval: Int = 2
        /// Consecutive frames a new role must be observed before a hand switches to it.
        public var framesToSwitch: Int = 3
        /// Consecutive frames needed to switch between one- and two-finger pointing (cheap: the gesture recognizer
        /// re-anchors without a jump, and a slow switch makes the start of a pinch pan instead).
        public var framesToSwitchFingers: Int = 2
        /// Consecutive frames needed to switch *into* `penGrip` (fast, so writing hands stop navigation at once).
        public var framesToEnterPenGrip: Int = 1
        /// A pointing hand whose pose cannot be measured (too few joints) keeps pointing for at most this many
        /// consecutive frames (≈ 0.27 s at 30 fps; blurred fast sweeps on real clips last about that long), then
        /// turns idle.
        public var maxNoEvidenceFrames: Int = 8
        /// The single remaining track is given to the single visible hand beyond the normal `maxTrackJump` gate only
        /// when it missed at most this many frames (a fast sweep often drops the hand for ~5 frames) …
        public var maxMissedFramesForLoneTrack: Int = 5
        /// … and the hand's anchor is within this many palm sizes of it (normal gate: `maxTrackJump`).
        public var maxLoneTrackJump: Double = 2.5
        /// Frames an unmatched track is kept alive, so a hand lost by Vision for a moment keeps its role.
        public var maxMissedFrames: Int = 5
        /// Max anchor travel between frames (in palm sizes) for two observations to be the same hand.
        public var maxTrackJump: Double = 1.5
        /// Palm size assumed when it cannot be measured (pixels).
        public var fallbackPalmSize: Double = 80

        /// Default parameters.
        public init() {}
    }

    /// Current parameters.
    public var parameters: Parameters

    private struct Track {
        var anchor: Vec2
        var palmSize: Double
        var holdsPen: Bool
        /// Pose a hand holding a pen may be leaving it for, and for how many consecutive frames it was seen; or the
        /// frames a pen grip was seen on a hand without one.
        var candidate: HandRole = .penGrip
        var candidateCount = 0
        var missedFrames = 0
        /// Image evidence of a pen on recent frames, one bit per frame (bit 0 = this frame).
        var evidenceHistory: UInt32 = 0
        /// Frames since the image evidence was last checked.
        var framesSinceCheck = 0
        /// Last image-evidence tip (image space), the search prior for the next check.
        var evidenceTip: Vec2?
    }

    private var tracks: [Track] = []
    private var pointing: PointingTracker

    /// Pen-tracing state shared with the engine's tip stage (trace cache, skin-exit switch).
    public let context: PenTraceContext

    /// Creates a classifier with no temporal state. Pass the `context` given to the engine's `PenTipDetector` so a
    /// frame's pen is traced once; by default the classifier keeps its own.
    public init(parameters: Parameters = .init(), context: PenTraceContext = PenTraceContext()) {
        self.parameters = parameters
        self.context = context
        pointing = PointingTracker(parameters: parameters)
    }

    /// Returns one hysteresis-filtered role per entry of `frame.hands`, same order.
    public mutating func classify(_ frame: FrameInput) -> [HandRole] {
        let imageSize = frame.image.size
        let hands = frame.hands
        let anchors = hands.map { HandMetrics.anchor($0, imageSize: imageSize) }
        let palms = hands.map { HandMetrics.palmSize($0, imageSize: imageSize) }

        // Greedy nearest-anchor assignment of current hands to existing tracks.
        var pairs: [(hand: Int, track: Int, distance: Double)] = []
        for (h, anchor) in anchors.enumerated() {
            guard let anchor else { continue }
            for (t, track) in tracks.enumerated() {
                let d = anchor.distance(to: track.anchor)
                let gate = parameters.maxTrackJump * max(track.palmSize, palms[h] ?? 0)
                if d <= gate { pairs.append((h, t, d)) }
            }
        }
        pairs.sort { $0.distance < $1.distance }
        var trackForHand = [Int?](repeating: nil, count: hands.count)
        var usedTracks = Set<Int>()
        for p in pairs where trackForHand[p.hand] == nil && !usedTracks.contains(p.track) {
            trackForHand[p.hand] = p.track
            usedTracks.insert(p.track)
        }
        // One hand and one track: during fast moves the anchor can leap past the gate (blurred frames report a
        // handful of scattered joints), but it is still the same hand, so it keeps its role.
        // Bounded in time and distance so a role does not carry over to a different hand.
        if hands.count == 1, tracks.count == 1, trackForHand[0] == nil, let anchor = anchors[0],
            tracks[0].missedFrames <= parameters.maxMissedFramesForLoneTrack,
            anchor.distance(to: tracks[0].anchor)
                <= parameters.maxLoneTrackJump * max(tracks[0].palmSize, palms[0] ?? 0)
        {
            trackForHand[0] = 0
            usedTracks.insert(0)
        }

        var newTracks: [Track] = []
        var holdsPen: [Bool] = []
        let penGrip = PenGripClassifier(parameters: parameters.penGrip)
        for (h, hand) in hands.enumerated() {
            var raw = instantaneousRole(hand, imageSize: imageSize)
            // A new hand's pen grip is trusted at once (it only suppresses navigation).
            var track =
                trackForHand[h].map { tracks[$0] }
                ?? Track(anchor: .zero, palmSize: 0, holdsPen: raw == .penGrip)
            track.missedFrames = 0
            if let anchor = anchors[h] { track.anchor = anchor }
            track.palmSize = palms[h] ?? (track.palmSize > 0 ? track.palmSize : parameters.fallbackPalmSize)
            // Image evidence of a held pen comes first: a writing hand's fingers can look like pointing.
            _ = applyImageGrip(penGrip, handIndex: h, hand: hand, frame: frame, raw: &raw, track: &track)
            // Entering takes `framesToEnterPenGrip` frames of a grip, leaving `framesToSwitch` frames of one other pose.
            if (raw == .penGrip) == track.holdsPen {
                track.candidateCount = 0
                track.candidate = .penGrip
            } else {
                track.candidateCount = raw == track.candidate ? track.candidateCount + 1 : 1
                track.candidate = raw
                let needed = raw == .penGrip ? parameters.framesToEnterPenGrip : parameters.framesToSwitch
                if track.candidateCount >= max(1, needed) {
                    track.holdsPen.toggle()
                    track.candidateCount = 0
                }
            }
            holdsPen.append(track.holdsPen)
            if anchors[h] != nil { newTracks.append(track) }
        }
        // Keep unmatched tracks for a few frames so a brief detection dropout does not reset the hand's role.
        for (t, var track) in tracks.enumerated() where !usedTracks.contains(t) {
            track.missedFrames += 1
            if track.missedFrames <= parameters.maxMissedFrames { newTracks.append(track) }
        }
        tracks = newTracks
        pointing.parameters = parameters
        return pointing.update(hands, holdsPen: holdsPen, imageSize: imageSize)
    }

    /// Real writing hands often hide the pinch: a hand holding a visible pen becomes a pen grip, even when its
    /// landmarks look like pointing (the index finger lies straight along the pen). Returns true when `raw` was set
    /// to `.penGrip` from image evidence.
    ///
    /// Hysteresis: becoming a pen grip takes strong evidence on this frame and evidence on `framesToConfirmImageGrip`
    /// of the last `imageGripConfirmWindow` frames (a blurred hand edge or shadow can look like a pen for a
    /// frame, and a real pen's trace can drop out for one); an
    /// existing pen grip is kept by any evidence. An established grip is re-checked in the image only every
    /// `imageGripRecheckInterval` frames (tracing is the classifier's main cost); in between, the last check stands.
    private func applyImageGrip(
        _ penGrip: PenGripClassifier, handIndex: Int, hand: HandObservation, frame: FrameInput, raw: inout HandRole,
        track: inout Track
    ) -> Bool {
        guard raw != .penGrip else {
            track.evidenceTip = nil
            track.evidenceHistory = 0
            return false
        }
        track.framesSinceCheck += 1
        let recheck =
            !track.holdsPen || track.evidenceTip == nil
            || track.framesSinceCheck >= parameters.imageGripRecheckInterval
        var found: PenGripClassifier.Evidence?
        if recheck {
            // The tip stage's last accepted tip is the best search prior; for a hand already holding a pen it also
            // counts as weak evidence when this frame's trace finds nothing (a blurred or briefly hidden pen).
            let size = frame.image.size
            let accepted = HandMetrics.anchor(hand, imageSize: size).flatMap { anchor in
                PenGeometry.handScale(hand, imageSize: size).flatMap { palm in
                    context.acceptedTip(
                        before: frame.timestamp, anchor: anchor, palm: palm, maxAge: Self.acceptedTipMaxAge)
                }
            }
            let fallback = penGrip.fallbackUse(hand, imageSize: size, isPenGrip: track.holdsPen)
            found = penGrip.imageGrip(
                hand, in: frame, prior: accepted ?? track.evidenceTip, context: context, handIndex: handIndex,
                fallback: fallback)
            if found == nil, track.holdsPen, let accepted,
                penGrip.proposesGrip(hand, imageSize: frame.image.size)
            {
                found = PenGripClassifier.Evidence(
                    tip: PenTipEstimate(position: accepted, confidence: 0.3, source: .imageTrace), isStrong: false)
            }
            track.evidenceTip = found?.tip.position
            track.framesSinceCheck = 0
        } else if let tip = track.evidenceTip {
            found = PenGripClassifier.Evidence(
                tip: PenTipEstimate(position: tip, confidence: 1, source: .imageTrace), isStrong: false)
        }
        // Evidence on `framesToConfirmImageGrip` of the last `imageGripConfirmWindow` frames (a dropped
        // trace does not restart the count).
        track.evidenceHistory = (track.evidenceHistory << 1) | (found == nil ? 0 : 1)
        let span = min(max(parameters.imageGripConfirmWindow, parameters.framesToConfirmImageGrip), 31)
        let window = UInt32((1 << span) - 1)
        let recent = (track.evidenceHistory & window).nonzeroBitCount
        guard let found else { return false }
        let keeps = track.holdsPen
        let enters = found.isStrong && recent >= parameters.framesToConfirmImageGrip
        guard keeps || enters else { return false }
        raw = .penGrip
        return true
    }

    /// Oldest tip-stage tip (seconds) used as the grip check's prior / weak evidence (one or two frames).
    static let acceptedTipMaxAge = 0.075

    /// Forgets all tracked hands.
    public mutating func reset() {
        tracks.removeAll()
        pointing.reset()
        context.reset()
    }

    /// Single-frame role of `hand` (no hysteresis).
    public func instantaneousRole(_ hand: HandObservation, imageSize: Vec2) -> HandRole {
        let p = parameters
        // Pen grip is decided first; only a hand that is not holding a pen can point.
        if PenGripClassifier(parameters: p.penGrip).landmarkGrip(hand, imageSize: imageSize) { return .penGrip }

        return PointingClassifier(parameters: p.pointing).role(hand, imageSize: imageSize)
    }
}
