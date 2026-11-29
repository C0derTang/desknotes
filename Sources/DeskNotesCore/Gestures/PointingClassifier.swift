import Foundation

/// One-finger / two-finger pointing decision from how far each fingertip *reaches* along the hand's forward axis
/// (pixel space, in knuckle widths).
///
/// Real Desk View pointing hands rest on the desk: the index finger is extended and leads while the middle, ring and
/// little fingers lie half-bent on the paper. From above those fingers do not look curled, so instead of judging
/// each finger's curl this compares reach:
/// - **one finger**: the index tip leads the middle, ring and little fingers by `minLeadMargin`. Vision sometimes
///   labels the leading index tip as the thumb tip (the real thumb is tucked under the hand); a thumb tip that leads
///   like an index finger is taken as the pointer.
/// - **two fingers**: index and middle tips are both extended, at similar reach and spread at least `minPairSpread`
///   apart (a V, or a spread hand). Ring and little may be curled or extended.
/// - anything else (a flat hand with the fingers together, a fist, too few joints to tell) is idle.
public struct PointingClassifier: Sendable {
    /// Thresholds, all in knuckle widths (index MCP → little MCP distance).
    public struct Parameters: Sendable {
        /// One finger: lead of the pointer tip over the middle/ring/little tips.
        public var minLeadMargin: Double = 0.22
        /// One finger: lead over the other fingers' joints when none of their tips is reported (stricter, because
        /// the tips of extended fingers would reach further than their joints).
        public var minLeadMarginWithoutTips: Double = 0.3
        /// The pointer tip (and both two-finger tips) must reach at least this far ahead of the knuckles.
        public var minExtension: Double = 0.7
        /// Two fingers: how far the index tip may reach beyond the middle tip (further = one finger leading).
        public var maxPairReachGap: Double = 0.35
        /// Two fingers: how far the index tip may trail the middle tip (the middle finger is longer, and in a spread
        /// hand the fan puts the index further back).
        public var maxPairReachTrail: Double = 0.75
        /// Two fingers: smallest sideways index–middle tip distance. A flat hand keeps its fingers together (≈ 0.2–0.3).
        public var minPairSpread: Double = 0.34
        /// Two fingers with the ring finger extended (a spread hand): the larger middle–ring / ring–little sideways
        /// tip gap must be at least this. A hand that only parts index and middle (e.g. after letting go of a pen)
        /// keeps the others together (≈ 0.1–0.2); a real spread fans them all (≈ 0.26–0.5).
        public var minOuterSpread: Double = 0.26
        /// A hand already pointing keeps one finger while its lead stays at least this (hysteresis).
        public var holdLeadMargin: Double = 0.12
        /// A hand already pointing with two fingers keeps them while their sideways spread stays at least this.
        public var holdPairSpread: Double = 0.27

        /// Default parameters (tuned on real Desk View recordings).
        public init() {}
    }

    /// The hand geometry behind a decision (exposed for tests, overlays and tuning).
    public struct Measurement: Sendable, Equatable {
        /// Unit forward axis (knuckles → fingertips), pixel space.
        public var forward: Vec2
        /// Knuckle width in pixels.
        public var scale: Double
        /// Finger whose tip leads: `.index`, or `.thumb` when Vision put the thumb label on the leading tip.
        public var pointer: Finger?
        /// Pointer tip position, pixel space.
        public var pointerTip: Vec2?
        /// Pointer-tip reach ahead of the knuckles.
        public var pointerExtension: Double?
        /// Pointer-tip lead over the middle, ring and little fingers; nil when none of them is reported.
        public var lead: Double?
        /// True when `lead` was measured against fingertips, false when only against other joints.
        public var leadAgainstTips: Bool
        /// Index-tip reach minus middle-tip reach.
        public var pairReachGap: Double?
        /// Index–middle tip distance across the forward axis (sideways spread; reach differences do not count).
        public var pairSpread: Double?
        /// The smaller of the index and middle tip reaches ahead of the knuckles.
        public var pairExtension: Double?
        /// Larger sideways gap of middle–ring and ring–little tips, when the ring finger is extended; nil when it is
        /// curled or unreported (a V sign).
        public var outerSpread: Double?
    }

    /// Current parameters.
    public var parameters: Parameters

    /// Creates a classifier.
    public init(parameters: Parameters = .init()) {
        self.parameters = parameters
    }

    /// Single-frame pointing role: `.pointing([.index])`, `.pointing([.index, .middle])` or `.idle`.
    public func role(_ hand: HandObservation, imageSize: Vec2) -> HandRole {
        guard let m = Self.measure(hand, imageSize: imageSize) else { return .idle }
        if isOneFinger(m) { return .pointing(fingers: [.index]) }
        if isTwoFingers(m) { return .pointing(fingers: [.index, .middle]) }
        return .idle
    }

    /// True when `m` shows one leading finger.
    public func isOneFinger(_ m: Measurement) -> Bool {
        guard m.pointer != nil, let ext = m.pointerExtension, let lead = m.lead else { return false }
        let margin = m.leadAgainstTips ? parameters.minLeadMargin : parameters.minLeadMarginWithoutTips
        return ext >= parameters.minExtension && lead >= margin
    }

    /// True when `m` shows index and middle extended side by side and spread apart.
    public func isTwoFingers(_ m: Measurement) -> Bool {
        guard let gap = m.pairReachGap, let spread = m.pairSpread, let ext = m.pairExtension else { return false }
        if let outer = m.outerSpread, outer < parameters.minOuterSpread { return false }
        return gap <= parameters.maxPairReachGap && gap >= -parameters.maxPairReachTrail
            && spread >= parameters.minPairSpread
            && ext >= parameters.minExtension
    }

    /// True when `m` still supports `role` under the looser hold thresholds (hysteresis for a hand already in it).
    public func holds(_ role: HandRole, _ m: Measurement) -> Bool {
        var loose = self
        switch role {
        case .pointing(fingers: [.index]):
            let relax = parameters.minLeadMargin - parameters.holdLeadMargin
            loose.parameters.minLeadMargin = parameters.holdLeadMargin
            loose.parameters.minLeadMarginWithoutTips = parameters.minLeadMarginWithoutTips - relax
            return loose.isOneFinger(m)
        case .pointing(fingers: [.index, .middle]):
            loose.parameters.minPairSpread = parameters.holdPairSpread
            return loose.isTwoFingers(m)
        default:
            return false
        }
    }

    /// Pixel-space tips a gesture should follow for a hand pointing with `fingers`, in finger order.
    ///
    /// One finger: the index tip, or the thumb-labeled tip when this frame shows it leading like a pointer (Vision
    /// put the thumb label on the index tip). Two fingers: both labeled tips, or none unless both are reported (a
    /// lone tip of a two-finger hand must not pan).
    public func trackedTips(for fingers: [Finger], in hand: HandObservation, imageSize: Vec2) -> [Vec2] {
        if fingers == [.index] {
            if let m = Self.measure(hand, imageSize: imageSize), m.pointer == .thumb, isOneFinger(m),
                let tip = m.pointerTip
            {
                return [tip]
            }
            return HandMetrics.pixel(.indexTip, hand, imageSize).map { [$0] } ?? []
        }
        let tips = fingers.compactMap { HandMetrics.pixel($0.tip, hand, imageSize) }
        return tips.count == fingers.count ? tips : []
    }

    /// Measures `hand`; nil when there are too few joints to find a forward axis and a hand scale.
    public static func measure(_ hand: HandObservation, imageSize: Vec2) -> Measurement? {
        guard let scale = knuckleWidth(hand, imageSize: imageSize),
            let (base, forward) = axis(hand, imageSize: imageSize)
        else { return nil }
        func px(_ joint: HandJoint) -> Vec2? { HandMetrics.pixel(joint, hand, imageSize) }
        func reach(_ p: Vec2) -> Double { (p - base).dot(forward) / scale }

        var m = Measurement(forward: forward, scale: scale, leadAgainstTips: false)
        // The thumb tip stands in for the pointer only when Vision put its label on the index tip: no index tip
        // reported, or both labels on (almost) the same spot. A real thumb that leads (e.g. a writing grip) is not one.
        var candidates: [(Finger, Vec2)] = []
        let indexTip = px(.indexTip)
        if let indexTip { candidates.append((.index, indexTip)) }
        if let thumbTip = px(.thumbTip),
            indexTip.map({ $0.distance(to: thumbTip) <= maxThumbStandInDistance * scale }) ?? true
        {
            candidates.append((.thumb, thumbTip))
        }
        if let best = candidates.max(by: { reach($0.1) < reach($1.1) }) {
            m.pointer = best.0
            m.pointerTip = best.1
            let r = reach(best.1)
            m.pointerExtension = r
            let others: [Finger] = [.middle, .ring, .little]
            let otherTips = others.compactMap { px($0.tip) }.map(reach)
            if let top = otherTips.max() {
                m.lead = r - top
                m.leadAgainstTips = true
            } else if let top = others.flatMap({ $0.joints.dropLast() }).compactMap(px).map(reach).max() {
                m.lead = r - top
            }
        }
        if let i = px(.indexTip), let mid = px(.middleTip) {
            m.pairReachGap = reach(i) - reach(mid)
            m.pairSpread = abs((i - mid).cross(forward)) / scale
            m.pairExtension = min(reach(i), reach(mid))
            // An extended ring finger must be spread too (a whole-hand spread), not lie against its neighbours.
            if let ring = px(.ringTip), reach(ring) >= extendedRingReach {
                var gaps = [abs((mid - ring).cross(forward)) / scale]
                if let little = px(.littleTip) { gaps.append(abs((ring - little).cross(forward)) / scale) }
                m.outerSpread = gaps.max()
            }
        }
        return m
    }

    /// Number of long (non-thumb) fingers whose tips reach at least `minExtension` knuckle widths ahead of the
    /// knuckle line (0 when the hand cannot be measured).
    public static func extendedLongFingers(
        _ hand: HandObservation, imageSize: Vec2, minExtension: Double = Parameters().minExtension
    ) -> Int {
        guard let scale = knuckleWidth(hand, imageSize: imageSize),
            let (base, forward) = axis(hand, imageSize: imageSize)
        else { return 0 }
        return longFingers.filter { f in
            HandMetrics.pixel(f.tip, hand, imageSize).map { ($0 - base).dot(forward) / scale >= minExtension } ?? false
        }.count
    }

    // MARK: - Geometry

    /// Extended-finger length (MCP → tip, projected) in knuckle widths, used only to estimate the hand scale when
    /// fewer than two knuckles are reported. Set slightly below typical proportions so a straight finger dominates.
    static func extendedLength(_ finger: Finger) -> Double {
        switch finger {
        case .thumb: 1.0
        case .index: 1.5
        case .middle: 1.65
        case .ring: 1.55
        case .little: 1.2
        }
    }

    /// Ring tip reach (knuckle widths) above which the ring finger counts as extended for `outerSpread`.
    static let extendedRingReach = 0.9

    /// Largest index-tip ↔ thumb-tip distance (knuckle widths) at which the thumb label may stand in for the index.
    static let maxThumbStandInDistance = 0.15

    /// Knuckle width ≈ palm size × this (adult proportions; used when only the wrist-based palm size is known).
    static let knuckleWidthPerPalm = 0.75

    /// The four long fingers, index first.
    static let longFingers: [Finger] = [.index, .middle, .ring, .little]

    /// Knuckle width (index MCP → little MCP) in pixels: the median of every reported knuckle pair, each scaled by
    /// how many knuckle gaps it spans; else from the wrist-based palm size; else from the longest reported finger.
    static func knuckleWidth(_ hand: HandObservation, imageSize: Vec2) -> Double? {
        let mcps = longFingers.enumerated().compactMap { i, f in
            HandMetrics.pixel(f.joints[0], hand, imageSize).map { (i, $0) }
        }
        var estimates: [Double] = []
        for a in 0..<mcps.count {
            for b in (a + 1)..<mcps.count {
                let gaps = Double(mcps[b].0 - mcps[a].0)
                estimates.append(mcps[a].1.distance(to: mcps[b].1) * 3 / gaps)
            }
        }
        if !estimates.isEmpty {
            estimates.sort()
            let n = estimates.count
            let median = n % 2 == 1 ? estimates[n / 2] : (estimates[n / 2 - 1] + estimates[n / 2]) / 2
            return median > 1e-6 && median.isFinite ? median : nil
        }
        if let palm = HandMetrics.palmSize(hand, imageSize: imageSize) { return palm * knuckleWidthPerPalm }
        let lengths = longFingers.compactMap { f -> Double? in
            guard let base = HandMetrics.pixel(f.joints[0], hand, imageSize),
                let tip = HandMetrics.pixel(f.tip, hand, imageSize)
            else { return nil }
            return base.distance(to: tip) / extendedLength(f)
        }
        guard let longest = lengths.max(), longest > 1e-6 else { return nil }
        return longest
    }

    /// Base point and unit forward axis (pixel space). With two or more knuckles the axis is the normal of the
    /// knuckle line, oriented toward the farthest finger joint (robust to how far each finger is bent); otherwise it
    /// runs from the knuckle (or wrist) to the centroid of the reported finger joints.
    static func axis(_ hand: HandObservation, imageSize: Vec2) -> (base: Vec2, forward: Vec2)? {
        func px(_ joint: HandJoint) -> Vec2? { HandMetrics.pixel(joint, hand, imageSize) }
        let mcps = longFingers.compactMap { px($0.joints[0]) }
        let distal = longFingers.flatMap { $0.joints.dropFirst() }.compactMap(px)
        guard !distal.isEmpty else { return nil }
        let distalCentroid = distal.reduce(Vec2.zero, +) / Double(distal.count)

        if mcps.count >= 2, let first = mcps.first, let last = mcps.last, first.distance(to: last) > 1e-6 {
            let base = mcps.reduce(Vec2.zero, +) / Double(mcps.count)
            let line = (last - first).normalized
            var normal = Vec2(-line.y, line.x)
            // Orient toward the finger joint farthest from the knuckle line: extended fingers reach much further
            // forward than curled ones fold back behind the knuckles.
            let farthest = distal.max { abs(($0 - base).dot(normal)) < abs(($1 - base).dot(normal)) } ?? distalCentroid
            let ahead = farthest - base
            if ahead.dot(normal) < 0 { normal = normal * -1 }
            return (base, normal)
        }
        guard let base = mcps.first ?? px(.wrist) else { return nil }
        let direction = distalCentroid - base
        guard direction.length > 1e-6 else { return nil }
        return (base, direction.normalized)
    }
}
