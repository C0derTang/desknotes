import DeskNotesCore
import Foundation

/// Builds the four pipeline stages (and the engine around them) from app settings. This is the single place where
/// stage implementations are chosen.
enum StageFactory {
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
    static func makeTip(_ s: TipSettings) -> any PenTipDetecting {
        var p = PenTipDetector.Parameters()
        p.mode = PenTipDetector.Mode(rawValue: s.mode.rawValue) ?? .auto
        p.markerColor = (s.markerColor.r, s.markerColor.g, s.markerColor.b)
        p.markerTolerance = s.markerTolerance
        return PenTipDetector(parameters: p)
    }

    /// Contact (pen-down) stage.
    static func makeContact(_ s: ContactSettings) -> any ContactEstimating {
        ContactEstimator(parameters: s.parameters)
    }

    /// Navigation-gesture stage.
    static func makeGestures() -> any GestureRecognizing { GestureRecognizer() }
}
