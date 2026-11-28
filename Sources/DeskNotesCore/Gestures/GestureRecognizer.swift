import Foundation

/// Turns pointing hands into pan (one finger) and pinch-zoom (two fingers) navigation events.
///
/// Fingertips are smoothed with a One Euro filter in pixel space, then pass through a "leash" dead-zone: the
/// emitted position only moves once the smoothed position is more than `deadzonePixels` away, so stationary
/// jitter produces no events while real motion is tracked with a constant, tiny lag.
public struct GestureRecognizer: GestureRecognizing {
    /// Engagement, dead-zone and smoothing parameters.
    public struct Parameters: Sendable {
        /// Consecutive frames of the same finger configuration before a gesture engages.
        public var engageFrames: Int = 4
        /// Leash radius in pixels for positions (and for the two-finger distance).
        public var deadzonePixels: Double = 2.5
        /// One Euro minimum cutoff (Hz) for fingertip smoothing.
        public var smoothingMinCutoff: Double = 1.0
        /// One Euro speed coefficient (per pixel/second) for fingertip smoothing.
        public var smoothingBeta: Double = 0.01
        /// One Euro derivative cutoff (Hz).
        public var smoothingDerivativeCutoff: Double = 1.0
        /// Frames the fingers may be lost (or show another configuration) before the gesture ends.
        public var releaseFrames: Int = 2
        /// Consecutive frames of the other configuration (one ⇄ two fingers) before switching gesture.
        public var switchFrames: Int = 2
        /// Per-event zoom scale clamp.
        public var minScale: Double = 0.8
        /// Per-event zoom scale clamp.
        public var maxScale: Double = 1.25
        /// Two fingers closer than this (pixels) produce no zoom (scale would be ill-conditioned).
        public var minPinchDistancePixels: Double = 4

        /// Default parameters.
        public init() {}
    }

    private enum Mode: Equatable { case pan, pinch }

    /// Current parameters.
    public var parameters: Parameters

    private var engaged: Mode?
    private var pending: Mode?
    private var pendingCount = 0
    private var missCount = 0

    private var pointFilter: OneEuroFilter2D
    private var distanceFilter: OneEuroFilter
    /// Leash anchors (pixel space) of the emitted position and two-finger distance.
    private var anchorPoint: Vec2 = .zero
    private var anchorDistance: Double = 0

    /// Creates an idle recognizer.
    public init(parameters: Parameters = .init()) {
        self.parameters = parameters
        pointFilter = OneEuroFilter2D(
            minCutoff: parameters.smoothingMinCutoff, beta: parameters.smoothingBeta,
            derivativeCutoff: parameters.smoothingDerivativeCutoff)
        distanceFilter = OneEuroFilter(
            minCutoff: parameters.smoothingMinCutoff, beta: parameters.smoothingBeta,
            derivativeCutoff: parameters.smoothingDerivativeCutoff)
    }

    /// Processes one frame; `roles` parallels `frame.hands`.
    public mutating func update(_ frame: FrameInput, roles: [HandRole], mapping: any DeskMapping) -> [NavigationEvent] {
        // Writing must never navigate.
        if roles.contains(.penGrip) {
            let wasEngaged = engaged != nil
            reset()
            return wasEngaged ? [.ended] : []
        }

        let tips = pointerTips(frame, roles: roles)
        let mode: Mode? =
            switch tips.count {
            case 1: .pan
            case 2: .pinch
            default: nil
            }
        let t = frame.timestamp

        guard let current = engaged else {
            guard let mode else {
                pending = nil
                pendingCount = 0
                return []
            }
            if mode != pending {
                pending = mode
                pendingCount = 0
                resetFilters()
            }
            pendingCount += 1
            let (point, distance) = filtered(tips, at: t)
            if pendingCount >= max(1, parameters.engageFrames) {
                engage(mode, point: point, distance: distance)
            }
            return []
        }

        if mode == current {
            missCount = 0
            pending = nil
            pendingCount = 0
            let (point, distance) = filtered(tips, at: t)
            return emit(point: point, distance: distance, mode: current, mapping: mapping, imageSize: frame.image.size)
        }

        missCount += 1
        if let mode {
            if mode == pending {
                pendingCount += 1
            } else {
                pending = mode
                pendingCount = 1
            }
            if pendingCount >= max(1, parameters.switchFrames) {
                // Re-engage on the new configuration from the current fingertips: no jump.
                resetFilters()
                let (point, distance) = filtered(tips, at: t)
                engage(mode, point: point, distance: distance)
                return []
            }
        } else {
            pending = nil
            pendingCount = 0
        }
        if missCount > parameters.releaseFrames {
            reset()
            return [.ended]
        }
        return []
    }

    /// Forgets all gesture state (no `.ended` is emitted).
    public mutating func reset() {
        engaged = nil
        pending = nil
        pendingCount = 0
        missCount = 0
        anchorPoint = .zero
        anchorDistance = 0
        resetFilters()
    }

    // MARK: - Internals

    private mutating func resetFilters() {
        pointFilter.reset()
        distanceFilter.reset()
    }

    private mutating func engage(_ mode: Mode, point: Vec2, distance: Double) {
        engaged = mode
        pending = nil
        pendingCount = 0
        missCount = 0
        anchorPoint = point
        anchorDistance = distance
    }

    /// Smoothed control point (single tip, or two-finger midpoint) and two-finger distance, pixel space.
    private mutating func filtered(_ tips: [Vec2], at t: TimeInterval) -> (Vec2, Double) {
        if tips.count == 2 {
            let mid = (tips[0] + tips[1]) / 2
            return (pointFilter.filter(mid, at: t), distanceFilter.filter(tips[0].distance(to: tips[1]), at: t))
        }
        return (pointFilter.filter(tips[0], at: t), 0)
    }

    private mutating func emit(point: Vec2, distance: Double, mode: Mode, mapping: any DeskMapping, imageSize: Vec2)
        -> [NavigationEvent]
    {
        var events: [NavigationEvent] = []
        let r = parameters.deadzonePixels

        if mode == .pinch, distance.isFinite, anchorDistance >= parameters.minPinchDistancePixels,
            distance >= parameters.minPinchDistancePixels
        {
            let gap = distance - anchorDistance
            if abs(gap) > r {
                let target = distance - (gap > 0 ? r : -r)
                let scale = min(max(target / anchorDistance, parameters.minScale), parameters.maxScale)
                let anchor = mapping.deskPoint(fromImage: point / imageSize)
                if scale.isFinite, anchor.x.isFinite, anchor.y.isFinite {
                    anchorDistance *= scale
                    events.append(.zoom(scale: scale, anchor: anchor))
                }
            }
        } else if mode == .pinch, distance.isFinite {
            // Distance too small to define a ratio: track it without zooming.
            anchorDistance = distance
        }

        let offset = point - anchorPoint
        let len = offset.length
        if len > r, point.x.isFinite, point.y.isFinite {
            let next = anchorPoint + offset * ((len - r) / len)
            let delta =
                mapping.deskPoint(fromImage: next / imageSize) - mapping.deskPoint(fromImage: anchorPoint / imageSize)
            if delta.x.isFinite, delta.y.isFinite {
                anchorPoint = next
                events.append(.pan(delta: delta))
            }
        }
        return events
    }

    /// Fingertips (pixel space) of all pointing hands, ordered by hand then finger.
    private func pointerTips(_ frame: FrameInput, roles: [HandRole]) -> [Vec2] {
        var tips: [Vec2] = []
        let size = frame.image.size
        for (i, role) in roles.enumerated() where i < frame.hands.count {
            guard case .pointing(let fingers) = role else { continue }
            for finger in fingers {
                if let p = HandMetrics.pixel(finger.tip, frame.hands[i], size) { tips.append(p) }
            }
        }
        return tips
    }
}
