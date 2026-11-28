import Foundation

/// Classifies each hand as pen grip / pointing / idle from landmark geometry, with per-hand temporal hysteresis.
public struct HandRoleClassifier: HandRoleClassifying {
    /// Thresholds (hand-relative, see `HandMetrics`) and hysteresis length.
    public struct Parameters: Sendable {
        /// Finger extension at or above which a finger counts as extended.
        public var extendedThreshold: Double = 0.7
        /// Finger extension at or below which a finger counts as curled. Between the two = ambiguous (→ idle).
        public var curledThreshold: Double = 0.45
        /// Pen grip: thumbTip–indexTip distance / palm size must be below this.
        public var maxPenPinchRatio: Double = 0.45
        /// Pen grip: index extension must be below this ("not fully extended").
        public var maxPenIndexExtension: Double = 0.95
        /// Pen grip: index extension must be at least this (rules out a fist, whose thumb also covers the index).
        public var minPenIndexExtension: Double = 0.1
        /// Consecutive frames a new role must be observed before a hand switches to it.
        public var framesToSwitch: Int = 3
        /// Consecutive frames needed to switch *into* `penGrip` (fast, so writing hands stop navigation at once).
        public var framesToEnterPenGrip: Int = 1
        /// Frames an unmatched track is kept alive, so a hand lost by Vision for a moment keeps its role.
        public var maxMissedFrames: Int = 5
        /// Max wrist travel between frames (in palm sizes) for two observations to be the same hand.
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
        var role: HandRole
        var candidate: HandRole
        var candidateCount: Int
        var missedFrames = 0
    }

    private var tracks: [Track] = []

    /// Creates a classifier with no temporal state.
    public init(parameters: Parameters = .init()) {
        self.parameters = parameters
    }

    /// Returns one hysteresis-filtered role per entry of `frame.hands`, same order.
    public mutating func classify(_ frame: FrameInput) -> [HandRole] {
        let imageSize = frame.image.size
        let hands = frame.hands
        let anchors = hands.map { HandMetrics.anchor($0, imageSize: imageSize) }
        let palms = hands.map { HandMetrics.palmSize($0, imageSize: imageSize) }

        // Greedy nearest-wrist assignment of current hands to existing tracks.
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

        var newTracks: [Track] = []
        var roles: [HandRole] = []
        for (h, hand) in hands.enumerated() {
            let raw = instantaneousRole(hand, imageSize: imageSize)
            var track: Track
            if let t = trackForHand[h] {
                track = tracks[t]
            } else {
                // New hands start idle, except a pen grip, which is trusted at once (it only suppresses navigation).
                let seed: HandRole = raw == .penGrip ? .penGrip : .idle
                track = Track(anchor: .zero, palmSize: 0, role: seed, candidate: seed, candidateCount: 0)
            }
            track.missedFrames = 0
            if let anchor = anchors[h] { track.anchor = anchor }
            track.palmSize = palms[h] ?? (track.palmSize > 0 ? track.palmSize : parameters.fallbackPalmSize)
            if raw == track.role {
                track.candidate = raw
                track.candidateCount = 0
            } else {
                if raw == track.candidate {
                    track.candidateCount += 1
                } else {
                    track.candidate = raw
                    track.candidateCount = 1
                }
                let needed = raw == .penGrip ? parameters.framesToEnterPenGrip : parameters.framesToSwitch
                if track.candidateCount >= max(1, needed) {
                    track.role = raw
                    track.candidateCount = 0
                }
            }
            roles.append(track.role)
            if anchors[h] != nil { newTracks.append(track) }
        }
        // Keep unmatched tracks for a few frames so a brief detection dropout does not reset the hand's role.
        for (t, var track) in tracks.enumerated() where !usedTracks.contains(t) {
            track.missedFrames += 1
            if track.missedFrames <= parameters.maxMissedFrames { newTracks.append(track) }
        }
        tracks = newTracks
        return roles
    }

    /// Forgets all tracked hands.
    public mutating func reset() {
        tracks.removeAll()
    }

    /// Single-frame role of `hand` (no hysteresis).
    public func instantaneousRole(_ hand: HandObservation, imageSize: Vec2) -> HandRole {
        guard let index = HandMetrics.extension(of: .index, in: hand, imageSize: imageSize) else { return .idle }
        let p = parameters

        if let pinch = HandMetrics.pinchRatio(hand, imageSize: imageSize), pinch < p.maxPenPinchRatio,
            index < p.maxPenIndexExtension, index >= p.minPenIndexExtension
        {
            return .penGrip
        }

        guard index >= p.extendedThreshold else { return .idle }
        // Curled fingers are often occluded by the back of the hand; a missing finger counts as curled.
        func isCurled(_ f: Finger) -> Bool {
            guard let e = HandMetrics.extension(of: f, in: hand, imageSize: imageSize) else { return true }
            return e <= p.curledThreshold
        }
        guard isCurled(.ring), isCurled(.little) else { return .idle }
        if isCurled(.middle) { return .pointing(fingers: [.index]) }
        if let middle = HandMetrics.extension(of: .middle, in: hand, imageSize: imageSize),
            middle >= p.extendedThreshold
        {
            return .pointing(fingers: [.index, .middle])
        }
        return .idle
    }
}
