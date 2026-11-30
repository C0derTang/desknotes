import Foundation

/// Follows each hand's pointing pose over time (per-hand hysteresis), from index and middle joints and the pen-grip
/// decision only: thumb, ring and little joints change nothing here.
struct PointingTracker: Sendable {
    /// Thresholds shared with the role classifier (see `HandRoleClassifier.Parameters`).
    var parameters: HandRoleClassifier.Parameters

    private struct Track {
        var anchor: Vec2
        var scale: Double
        /// `.idle` or `.pointing`; a hand holding a pen is idle here.
        var role: HandRole = .idle
        var candidate: HandRole = .idle
        var candidateCount = 0
        var missedFrames = 0
        /// Consecutive frames in which a pointing role was kept only for lack of evidence.
        var noEvidenceFrames = 0
    }

    private var tracks: [Track] = []

    init(parameters: HandRoleClassifier.Parameters) {
        self.parameters = parameters
    }

    /// One role per hand, same order: `.penGrip` where `holdsPen`, else the debounced pointing pose.
    mutating func update(_ hands: [HandObservation], holdsPen: [Bool], imageSize: Vec2) -> [HandRole] {
        let anchors = hands.map { Self.anchor($0, imageSize: imageSize) }
        let scales = hands.map { PointingClassifier.pointingScale($0, imageSize: imageSize) }
        let trackForHand = assign(anchors: anchors, scales: scales)
        let used = Set(trackForHand.compactMap { $0 })
        var newTracks: [Track] = []
        var roles: [HandRole] = []
        for (h, hand) in hands.enumerated() {
            let known = trackForHand[h].map { tracks[$0] }
            guard let anchor = anchors[h] ?? known?.anchor else {
                roles.append(holdsPen[h] ? .penGrip : .idle)
                continue
            }
            var track = known ?? Track(anchor: anchor, scale: parameters.fallbackPalmSize)
            track.anchor = anchor
            track.scale = scales[h] ?? track.scale
            track.missedFrames = 0
            step(&track, hand: hand, holdsPen: holdsPen[h], imageSize: imageSize)
            roles.append(holdsPen[h] ? .penGrip : track.role)
            newTracks.append(track)
        }
        // Keep unmatched tracks for a few frames so a brief detection dropout does not reset the hand's role.
        for (t, var track) in tracks.enumerated() where !used.contains(t) {
            track.missedFrames += 1
            if track.missedFrames <= parameters.maxMissedFrames { newTracks.append(track) }
        }
        tracks = newTracks
        return roles
    }

    /// Forgets all tracked hands.
    mutating func reset() {
        tracks.removeAll()
    }

    /// Debounces this frame's pose into the track's role. While the hand holds a pen its role is idle, but its pose
    /// keeps counting, so a hand that already points when the grip ends starts pointing at once.
    private func step(_ track: inout Track, hand: HandObservation, holdsPen: Bool, imageSize: Vec2) {
        let classifier = PointingClassifier(parameters: parameters.pointing)
        let measured = PointingClassifier.measure(hand, imageSize: imageSize)
        var raw = classifier.role(hand, imageSize: imageSize)
        if holdsPen { track.role = .idle }
        if raw == .idle, case .pointing = track.role {
            if let m = measured, classifier.holds(track.role, m) {
                // Hysteresis: a pointing hand keeps its pose on weaker evidence than it took to enter it.
                raw = track.role
            } else if measured.map({ classifier.decides(track.role, $0) }) ?? false {
                track.noEvidenceFrames = 0
            } else if track.noEvidenceFrames < parameters.maxNoEvidenceFrames {
                // Too few joints to judge the pose (motion blur, Vision dropout): no evidence either way, so a
                // pointing hand keeps pointing for a while instead of decaying to idle.
                track.noEvidenceFrames += 1
                return
            } else {
                // Still nothing to judge: let it go idle at once rather than hold the pose indefinitely.
                track.role = .idle
                track.candidate = .idle
                track.candidateCount = 0
            }
        }
        track.noEvidenceFrames = 0
        guard raw != track.role else {
            track.candidate = raw
            track.candidateCount = 0
            return
        }
        track.candidateCount = raw == track.candidate ? track.candidateCount + 1 : 1
        track.candidate = raw
        var needed = parameters.framesToSwitch
        if case .pointing = raw, case .pointing = track.role { needed = parameters.framesToSwitchFingers }
        if !holdsPen, track.candidateCount >= max(1, needed) {
            track.role = raw
            track.candidateCount = 0
        }
    }

    /// Greedy nearest-anchor assignment of the hands to the existing tracks. One hand and one track: during fast moves
    /// the anchor can leap past the gate (blurred frames report a handful of scattered joints, or none of these two
    /// fingers), but it is still the same hand; bounded in time and distance so a role does not carry over to another.
    private func assign(anchors: [Vec2?], scales: [Double?]) -> [Int?] {
        var pairs: [(hand: Int, track: Int, distance: Double)] = []
        for (h, anchor) in anchors.enumerated() {
            guard let anchor else { continue }
            for (t, track) in tracks.enumerated() {
                let d = anchor.distance(to: track.anchor)
                if d <= parameters.maxTrackJump * max(track.scale, scales[h] ?? 0) { pairs.append((h, t, d)) }
            }
        }
        pairs.sort { $0.distance < $1.distance }
        var trackForHand = [Int?](repeating: nil, count: anchors.count)
        var used = Set<Int>()
        for p in pairs where trackForHand[p.hand] == nil && !used.contains(p.track) {
            trackForHand[p.hand] = p.track
            used.insert(p.track)
        }
        if anchors.count == 1, tracks.count == 1, trackForHand[0] == nil,
            tracks[0].missedFrames <= parameters.maxMissedFramesForLoneTrack
        {
            let jump = anchors[0].map { $0.distance(to: tracks[0].anchor) } ?? 0
            if jump <= parameters.maxLoneTrackJump * max(tracks[0].scale, scales[0] ?? 0) { trackForHand[0] = 0 }
        }
        return trackForHand
    }

    /// Confidence-weighted centroid (pixels) of the index and middle joints, nil when none is reported.
    static func anchor(_ hand: HandObservation, imageSize: Vec2) -> Vec2? {
        var sum = Vec2.zero
        var weight = 0.0
        for name in Finger.index.joints + Finger.middle.joints {
            guard let joint = hand.joints[name] else { continue }
            let w = Double(joint.confidence)
            guard w > 0, joint.location.x.isFinite, joint.location.y.isFinite else { continue }
            sum += joint.location * imageSize * w
            weight += w
        }
        return weight > 1e-6 ? sum / weight : nil
    }
}
