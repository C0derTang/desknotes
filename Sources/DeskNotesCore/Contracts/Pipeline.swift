// CONTRACT FILE — shared by every module. Change only via an issue that is explicitly about contracts.
//
// Per-frame tracking pipeline (wired together by TrackingEngine):
//
//   FrameInput ──► HandRoleClassifying ──► [HandRole]
//        │                                    │ penGrip hand
//        ├──────────────► PenTipDetecting ◄───┘
//        │                      │ PenTipEstimate?
//        ├──────────────► ContactEstimating ──► ContactEstimate (isDown)
//        │                      │
//        │                      └─► InkEvent stream (began/moved/ended, desk space after DeskMapping)
//        └──────────────► GestureRecognizing (pointing hands) ──► [NavigationEvent]

import Foundation

/// Everything the tracking pipeline knows about one camera frame.
public struct FrameInput: Sendable {
    /// Seconds, monotonic (capture presentation time).
    public var timestamp: TimeInterval
    /// Analysis-resolution frame (e.g. 960×720). Image space maps onto this image's full extent.
    public var image: BGRAImage
    /// Grayscale copy of `image` (computed once per frame by the producer).
    public var luma: LumaImage
    /// Hands detected in this frame (image space).
    public var hands: [HandObservation]

    public init(timestamp: TimeInterval, image: BGRAImage, luma: LumaImage? = nil, hands: [HandObservation]) {
        self.timestamp = timestamp
        self.image = image
        self.luma = luma ?? image.luma()
        self.hands = hands
    }

    /// Image space → pixel space of the analysis image.
    @inlinable public func toPixels(_ p: Vec2) -> Vec2 { Vec2(p.x * Double(image.width), p.y * Double(image.height)) }
    /// Pixel space of the analysis image → image space.
    @inlinable public func toNormalized(_ p: Vec2) -> Vec2 {
        Vec2(p.x / Double(image.width), p.y / Double(image.height))
    }
}

// MARK: - Hand roles

public enum HandRole: Sendable, Equatable {
    /// Hand is holding a pen in a writing grip.
    case penGrip
    /// Hand is pointing with the listed extended fingers (e.g. [.index] = one finger, [.index, .middle] = two).
    case pointing(fingers: [Finger])
    /// Hand present but not in a recognized pose (open palm, fist, transitioning…).
    case idle
}

public protocol HandRoleClassifying {
    /// Returns one role per entry of `frame.hands`, same order. Implementations may keep temporal state.
    mutating func classify(_ frame: FrameInput) -> [HandRole]
    /// Forget temporal state (hand tracks, hysteresis).
    mutating func reset()
}

extension HandRoleClassifying {
    public mutating func reset() {}
}

// MARK: - Pen tip

public enum TipSource: String, Sendable, Codable, Hashable {
    /// Found by tracing the pen body in the image outward from the grip.
    case imageTrace
    /// Found by locating a user-chosen color marker on/near the tip.
    case colorMarker
    /// Image evidence failed; extrapolated from hand landmarks.
    case gripExtrapolation
}

public struct PenTipEstimate: Sendable, Equatable {
    /// Tip position, image space.
    public var position: Vec2
    /// Confidence in [0, 1].
    public var confidence: Double
    public var source: TipSource
    /// Unit pen-axis direction in pixel space pointing from the tip back toward the grip, when known.
    public var axis: Vec2?
    /// Index into `FrameInput.hands` of the holding hand, when known.
    public var handIndex: Int?

    public init(position: Vec2, confidence: Double, source: TipSource, axis: Vec2? = nil, handIndex: Int? = nil) {
        self.position = position
        self.confidence = confidence
        self.source = source
        self.axis = axis
        self.handIndex = handIndex
    }
}

public protocol PenTipDetecting {
    /// `handIndex` = index into `frame.hands` of the pen-grip hand, or nil when no grip hand was classified
    /// (detectors that do not need a hand, like color-marker tracking, still run).
    mutating func detect(_ frame: FrameInput, handIndex: Int?) -> PenTipEstimate?
    /// Forget temporal state (priors, recent pen lengths).
    mutating func reset()
}

extension PenTipDetecting {
    public mutating func reset() {}
}

// MARK: - Contact (pen down)

public struct ContactEstimate: Sendable, Equatable {
    /// Fused probability that the tip is touching the desk, in [0, 1].
    public var probability: Double
    /// Debounced decision (with hysteresis); this is what drives inking.
    public var isDown: Bool
    /// Named raw signals for the debug overlay / replay metrics (e.g. "shadowGap": 0.12).
    public var signals: [String: Double]

    public init(probability: Double, isDown: Bool, signals: [String: Double] = [:]) {
        self.probability = probability
        self.isDown = isDown
        self.signals = signals
    }

    public static let up = ContactEstimate(probability: 0, isDown: false)
}

public protocol ContactEstimating {
    /// Called every frame (also when `tip` is nil, so it can update background models and release contact).
    mutating func update(_ frame: FrameInput, tip: PenTipEstimate?) -> ContactEstimate
    /// Forget temporal state (e.g. after recalibration).
    mutating func reset()
}

// MARK: - Output events

public enum InkEvent: Sendable, Equatable {
    /// Point in desk space.
    case began(Vec2, time: TimeInterval)
    case moved(Vec2, time: TimeInterval)
    case ended(time: TimeInterval)
}

public enum NavigationEvent: Sendable, Equatable {
    /// One-finger drag. `delta` in desk space (content should follow the finger).
    case pan(delta: Vec2)
    /// Two-finger pinch. `scale` = multiplicative change since the previous event; `anchor` in desk space.
    /// Implementations may emit a `.pan` alongside for centroid motion.
    case zoom(scale: Double, anchor: Vec2)
    /// The current gesture finished (finger lifted / left view / pose changed).
    case ended
}

public protocol GestureRecognizing {
    /// `roles` parallels `frame.hands`. `mapping` converts finger positions to desk space.
    mutating func update(_ frame: FrameInput, roles: [HandRole], mapping: any DeskMapping) -> [NavigationEvent]
    mutating func reset()
}
