import DeskNotesCore
import Foundation

/// Builds the four pipeline stages (and the engine around them) from app settings and the desk calibration. This is
/// the single place where stage implementations are chosen.
enum StageFactory {
    /// A fresh engine with stages built from `settings`; the pen stages' direction prior comes from `mapping`.
    static func makeEngine(settings: TrackingSettings, mapping: any DeskMapping) -> TrackingEngine {
        var config = TrackingEngine.Configuration()
        config.penDownMode = settings.penDownMode
        // A debounced estimator reports down `framesToDown - 1` frames after the touch (see `backdateFrames`).
        config.backdateFrames = max(settings.contact.framesToDown - 1, 0)
        config.inkCapture = settings.captureInk ? InkCapture.Configuration() : nil
        // One pen-tracing context for both pen stages: the grip check's trace of a frame is reused for the tip, and
        // both trace with the same direction prior (pens point away from the writer: desk-space up in the image).
        let pen = PenTraceContext()
        pen.setDirectionPrior(from: mapping)
        return TrackingEngine(
            roles: makeRoles(context: pen), tip: makeTip(settings.tip, context: pen),
            contact: makeContact(settings.contact),
            gestures: makeGestures(), mapping: mapping, configuration: config)
    }

    /// Hand-role stage.
    static func makeRoles(context: PenTraceContext = PenTraceContext()) -> any HandRoleClassifying {
        HandRoleClassifier(context: context)
    }

    /// Pen-tip stage.
    static func makeTip(_ s: TipSettings, context: PenTraceContext = PenTraceContext()) -> any PenTipDetecting {
        var p = PenTipDetector.Parameters()
        p.mode = PenTipDetector.Mode(rawValue: s.mode.rawValue) ?? .auto
        p.markerColor = (s.markerColor.r, s.markerColor.g, s.markerColor.b)
        p.markerTolerance = s.markerTolerance
        return PenTipDetector(parameters: p, context: context)
    }

    /// Contact (pen-down) stage.
    static func makeContact(_ s: ContactSettings) -> any ContactEstimating {
        ContactEstimator(parameters: s.parameters)
    }

    /// Navigation-gesture stage.
    static func makeGestures() -> any GestureRecognizing { GestureRecognizer() }
}
