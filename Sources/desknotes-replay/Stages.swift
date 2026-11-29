import DeskNotesCore
import Foundation

/// The four pipeline stages handed to `TrackingEngine`.
struct Stages {
    var roles: any HandRoleClassifying
    var tip: any PenTipDetecting
    var contact: any ContactEstimating
    var gestures: any GestureRecognizing
}

/// Builds the pipeline stages with default parameters; the pen stages' direction prior comes from `mapping`.
func makeStages(_ options: ReplayOptions, mapping: any DeskMapping = IdentityDeskMapping()) -> Stages {
    // One pen-tracing context for both pen stages: the grip check's trace of a frame is reused for the tip.
    let pen = PenTraceContext()
    pen.setDirectionPrior(from: mapping)
    return Stages(
        roles: HandRoleClassifier(context: pen), tip: PenTipDetector(context: pen), contact: ContactEstimator(),
        gestures: GestureRecognizer())
}

/// Builds an engine over `stages` with `mapping` (identity by default); `cpuTime` times the stages in thread CPU time.
func makeEngine(_ stages: Stages, mapping: any DeskMapping = IdentityDeskMapping(), cpuTime: Bool = false)
    -> TrackingEngine
{
    var config = TrackingEngine.Configuration()
    config.backdateFrames = ContactEstimator.Parameters().framesToDown - 1
    return TrackingEngine(
        roles: stages.roles, tip: stages.tip, contact: stages.contact, gestures: stages.gestures,
        mapping: mapping, configuration: config, clock: cpuTime ? threadCPUMilliseconds : wallMilliseconds)
}

/// Monotonic wall-clock milliseconds (the engine's default clock).
@Sendable func wallMilliseconds() -> Double {
    Double(DispatchTime.now().uptimeNanoseconds) / 1_000_000
}
