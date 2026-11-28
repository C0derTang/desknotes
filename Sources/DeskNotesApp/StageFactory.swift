import DeskNotesCore
import Foundation

/// Builds the four pipeline stages (and the engine around them) from app settings. This is the single place where
/// stage implementations are chosen, so swapping in the real pen-tip (#7) and contact (#8) stages is local to it.
enum StageFactory {
    /// True while the contact stage is a placeholder, so `PenDownMode.auto` cannot draw yet.
    // TODO(#8): set to false once `ContactEstimator` is wired in below.
    static let contactIsStub = true

    /// A fresh engine with stages built from `settings`.
    static func makeEngine(settings: TrackingSettings, mapping: any DeskMapping) -> TrackingEngine {
        var config = TrackingEngine.Configuration()
        config.penDownMode = settings.penDownMode
        // A debounced estimator reports down `framesToDown - 1` frames after the touch (see `backdateFrames`).
        config.backdateFrames = max(settings.contact.framesToDown - 1, 0)
        return TrackingEngine(
            roles: makeRoles(), tip: makeTip(settings.tip), contact: makeContact(settings.contact),
            gestures: makeGestures(), mapping: mapping, configuration: config)
    }

    /// Hand-role stage.
    static func makeRoles() -> any HandRoleClassifying { HandRoleClassifier() }

    /// Pen-tip stage.
    // TODO(#7): return `PenTipDetector` with parameters mode = `PenTipDetector.Mode(rawValue: s.mode.rawValue)`,
    // markerColor = (s.markerColor.r, s.markerColor.g, s.markerColor.b), markerTolerance = s.markerTolerance.
    static func makeTip(_ s: TipSettings) -> any PenTipDetecting { GripMidpointTipStub() }

    /// Contact (pen-down) stage.
    // TODO(#8): return `ContactEstimator` with parameters downThreshold/upThreshold/framesToDown/framesToUp from `s`.
    static func makeContact(_ s: ContactSettings) -> any ContactEstimating { NeverDownContactStub() }

    /// Navigation-gesture stage.
    static func makeGestures() -> any GestureRecognizing { GestureRecognizer() }
}

/// TEMPORARY stand-in for the pen-tip detector (#7): the grip hand's thumb-tip/index-tip midpoint.
// TODO(#7): delete once `PenTipDetector` lands.
struct GripMidpointTipStub: PenTipDetecting {
    mutating func detect(_ frame: FrameInput, handIndex: Int?) -> PenTipEstimate? {
        guard let handIndex, handIndex < frame.hands.count else { return nil }
        let hand = frame.hands[handIndex]
        guard let thumb = hand.point(.thumbTip), let index = hand.point(.indexTip) else { return nil }
        let tip = (thumb + index) / 2
        var axis: Vec2?
        if let wrist = hand.point(.wrist) {
            let a = (frame.toPixels(wrist) - frame.toPixels(tip)).normalized
            if a != .zero { axis = a }
        }
        return PenTipEstimate(
            position: tip, confidence: 0.3, source: .gripExtrapolation, axis: axis, handIndex: handIndex)
    }
}

/// TEMPORARY stand-in for the contact estimator (#8): never reports pen down.
// TODO(#8): delete once `ContactEstimator` lands.
struct NeverDownContactStub: ContactEstimating {
    mutating func update(_ frame: FrameInput, tip: PenTipEstimate?) -> ContactEstimate { .up }
    mutating func reset() {}
}
