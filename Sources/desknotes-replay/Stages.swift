import DeskNotesCore

/// The four pipeline stages handed to `TrackingEngine`.
struct Stages {
    var roles: any HandRoleClassifying
    var tip: any PenTipDetecting
    var contact: any ContactEstimating
    var gestures: any GestureRecognizing
}

/// Builds the pipeline stages with default parameters.
func makeStages(_ options: ReplayOptions) -> Stages {
    Stages(
        roles: HandRoleClassifier(), tip: PenTipDetector(), contact: ContactEstimator(),
        gestures: GestureRecognizer())
}

/// Builds an engine over `stages` with an identity desk mapping.
func makeEngine(_ stages: Stages) -> TrackingEngine {
    var config = TrackingEngine.Configuration()
    config.backdateFrames = ContactEstimator.Parameters().framesToDown - 1
    return TrackingEngine(
        roles: stages.roles, tip: stages.tip, contact: stages.contact, gestures: stages.gestures,
        mapping: IdentityDeskMapping(), configuration: config)
}
