import Foundation

/// Who decides whether the pen is down (inking).
public enum PenDownMode: String, Sendable, Codable, CaseIterable {
    /// The injected `ContactEstimating` stage decides.
    case auto
    /// A pen-grip hand with a visible tip inside the desk region is down (debug / fallback).
    case whileGripping
    /// An external signal (e.g. a held key) decides — see `TrackingEngine.externalPenDown`.
    case external
}

/// Everything `TrackingEngine.process(_:)` produced for one frame.
public struct TrackingOutput: Sendable {
    /// Ink events for this frame, in order (desk space).
    public var ink: [InkEvent]
    /// Navigation events for this frame, in order (empty while a stroke is active, apart from a closing `.ended`).
    public var navigation: [NavigationEvent]
    /// Hand roles as passed to the gesture stage (pointing hands outside the desk region demoted to `.idle`).
    public var roles: [HandRole]
    /// Raw pen tip estimate, image space.
    public var tip: PenTipEstimate?
    /// Hover-filtered tip position in desk space (nil when there is no tip inside the desk region).
    public var smoothedTipDesk: Vec2?
    /// The contact stage's estimate (always reported, even when `PenDownMode` bypasses its decision).
    public var contact: ContactEstimate
    /// Milliseconds per stage ("roles", "tip", "contact", "ink", "capture" when ink capture is on, "gestures",
    /// "total"), from the injected clock.
    public var timings: [String: Double]
    /// Ink-capture changes this frame (nil when ink capture is off or nothing changed).
    public var capturedInk: CapturedInkUpdate?

    /// Creates an output value.
    public init(
        ink: [InkEvent] = [], navigation: [NavigationEvent] = [], roles: [HandRole] = [],
        tip: PenTipEstimate? = nil, smoothedTipDesk: Vec2? = nil, contact: ContactEstimate = .up,
        timings: [String: Double] = [:], capturedInk: CapturedInkUpdate? = nil
    ) {
        self.ink = ink
        self.navigation = navigation
        self.roles = roles
        self.tip = tip
        self.smoothedTipDesk = smoothedTipDesk
        self.contact = contact
        self.timings = timings
        self.capturedInk = capturedInk
    }
}
