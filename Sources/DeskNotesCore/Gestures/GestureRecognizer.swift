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
        /// A fingertip moving more than this many palm sizes in one frame is treated as a different finger
        /// (e.g. one hand stopped pointing as another started): the gesture re-engages without emitting a jump.
        public var maxTipJumpPalms: Double = 1.0
        /// Palm size assumed when the pointing hand's palm cannot be measured (pixels).
        public var fallbackPalmPixels: Double = 80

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
    /// Raw fingertips (pixel space) and number of contributing hands seen on the last frame with pointers.
    private var lastTips: [Vec2] = []
    private var lastHandCount = 0

    private struct Pointers {
        var tips: [Vec2] = []
        var handCount = 0
        var palm: Double?
    }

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

        let pointers = pointerTips(frame, roles: roles)
        let tips = pointers.tips
        let discontinuous = isDiscontinuous(pointers)
        if !tips.isEmpty {
            lastTips = tips
            lastHandCount = pointers.handCount
        }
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
            if mode != pending || discontinuous {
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
            if discontinuous {
                // Different source finger/hand: restart from the current tips without emitting the jump.
                resetFilters()
                let (point, distance) = filtered(tips, at: t)
                engage(current, point: point, distance: distance)
                return []
            }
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
        lastTips = []
        lastHandCount = 0
        resetFilters()
    }

    // MARK: - Internals

    /// True when the pointers cannot be the same fingers as last frame: the tip or contributing hand count changed, or
    /// some tip is farther than `maxTipJumpPalms` palm sizes from every previous tip.
    private func isDiscontinuous(_ pointers: Pointers) -> Bool {
        guard !pointers.tips.isEmpty, !lastTips.isEmpty else { return false }
        if pointers.tips.count != lastTips.count || pointers.handCount != lastHandCount { return true }
        let limit = parameters.maxTipJumpPalms * (pointers.palm ?? parameters.fallbackPalmPixels)
        for tip in pointers.tips {
            let nearest = lastTips.map { $0.distance(to: tip) }.min() ?? 0
            if nearest > limit { return true }
        }
        return false
    }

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

    /// Fingertips (pixel space) of all pointing hands, ordered by hand then finger, with the hands' mean palm size.
    private func pointerTips(_ frame: FrameInput, roles: [HandRole]) -> Pointers {
        var out = Pointers()
        var palmSum = 0.0
        var palmCount = 0
        let size = frame.image.size
        for (i, role) in roles.enumerated() where i < frame.hands.count {
            guard case .pointing(let fingers) = role else { continue }
            let before = out.tips.count
            for finger in fingers {
                if let p = HandMetrics.pixel(finger.tip, frame.hands[i], size) { out.tips.append(p) }
            }
            guard out.tips.count > before else { continue }
            out.handCount += 1
            if let palm = HandMetrics.palmSize(frame.hands[i], imageSize: size) {
                palmSum += palm
                palmCount += 1
            }
        }
        if palmCount > 0 { out.palm = palmSum / Double(palmCount) }
        return out
    }
}
