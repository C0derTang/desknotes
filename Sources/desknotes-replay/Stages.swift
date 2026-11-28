import DeskNotesCore

/// The four pipeline stages handed to `TrackingEngine`.
struct Stages {
    var roles: any HandRoleClassifying
    var tip: any PenTipDetecting
    var contact: any ContactEstimating
    var gestures: any GestureRecognizing
    /// Human-readable names of stages that are temporary stand-ins (flagged in every report).
    var stubs: [String]
}

/// Builds the pipeline stages. Master swaps the two stubs for the real detector/estimator in a follow-up.
func makeStages(_ options: ReplayOptions) -> Stages {
    Stages(
        roles: HandRoleClassifier(),
        // TODO(#7): replace with the real pen tip detector.
        tip: StubGripTipDetector(),
        // TODO(#8): replace with the real contact estimator.
        contact: StubGripContactEstimator(),
        gestures: GestureRecognizer(),
        stubs: ["tip(#7: grip extrapolation)", "contact(#8: down while grip present)"])
}

/// Builds an engine over `stages` with an identity desk mapping.
func makeEngine(_ stages: Stages) -> TrackingEngine {
    TrackingEngine(
        roles: stages.roles, tip: stages.tip, contact: stages.contact, gestures: stages.gestures,
        mapping: IdentityDeskMapping())
}

// TODO(#7): temporary stub. Tip = thumbTip/indexTip midpoint of the grip hand, reported as `.gripExtrapolation`.
struct StubGripTipDetector: PenTipDetecting {
    mutating func detect(_ frame: FrameInput, handIndex: Int?) -> PenTipEstimate? {
        guard let i = handIndex, frame.hands.indices.contains(i) else { return nil }
        let hand = frame.hands[i]
        guard let thumb = hand.point(.thumbTip), let index = hand.point(.indexTip) else { return nil }
        return PenTipEstimate(position: (thumb + index) / 2, confidence: 0.3, source: .gripExtrapolation, handIndex: i)
    }

    mutating func reset() {}
}

// TODO(#8): temporary stub. Ground-truth-free heuristic: down whenever a tip (hence a grip hand) is present.
struct StubGripContactEstimator: ContactEstimating {
    mutating func update(_ frame: FrameInput, tip: PenTipEstimate?) -> ContactEstimate {
        let down = tip != nil
        return ContactEstimate(probability: down ? 1 : 0, isDown: down, signals: ["STUB": 1])
    }

    mutating func reset() {}
}
