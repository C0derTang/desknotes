import Foundation

/// One-finger / two-finger pointing decision from the index and middle fingers only (pixel space, in knuckle widths).
///
/// Thumb, ring and little joints are never read: they neither support nor veto a pan or zoom. Real Desk View pointing
/// hands rest on the desk, so from above the other fingers do not look curled; instead of judging curl this compares
/// the two fingers:
/// - **one finger**: the index finger is extended and its tip leads the middle finger along the index direction.
/// - **two fingers**: index and middle are both extended, at similar reach, with their tips spread apart sideways.
/// - anything else (index and middle together, index bent, too few joints to tell) is idle.
public struct PointingClassifier: Sendable {
    /// Thresholds, all in knuckle widths (index MCP → little MCP distance, estimated from index and middle joints).
    public struct Parameters: Sendable {
        /// One finger: lead of the index tip over the middle tip.
        public var minLeadMargin: Double = 0.22
        /// One finger: lead over the middle DIP when the middle tip is not reported (stricter, because the tip of an
        /// extended finger would reach further than its DIP).
        public var minLeadMarginWithoutTips: Double = 0.3
        /// The index finger (and for two fingers the middle finger too) must reach at least this far from its knuckle.
        public var minExtension: Double = 0.7
        /// One finger: the index finger must reach at least this far when the end of the middle finger is not reported.
        public var minExtensionAlone: Double = 1.0
        /// Two fingers: how far the index tip may reach beyond the middle tip (further = one finger leading).
        public var maxPairReachGap: Double = 0.35
        /// Two fingers: how far the index tip may trail the middle tip (the middle finger is longer).
        public var maxPairReachTrail: Double = 0.75
        /// Two fingers: smallest sideways index–middle tip distance (fingers held together: ≈ 0.2–0.26).
        public var minPairSpread: Double = 0.34
        /// A hand already pointing keeps one finger while its lead stays at least this (hysteresis).
        public var holdLeadMargin: Double = 0.12
        /// A hand already pointing with two fingers keeps them while their sideways spread stays at least this.
        public var holdPairSpread: Double = 0.27

        /// Default parameters.
        public init() {}
    }

    /// The index/middle geometry behind a decision (exposed for tests, overlays and tuning).
    public struct Measurement: Sendable, Equatable {
        /// Unit direction of the index finger (MCP → tip), pixel space.
        public var forward: Vec2
        /// Knuckle width in pixels.
        public var scale: Double
        /// Index tip distance from its knuckle; 0 when the finger is bent.
        public var indexExtension: Double
        /// Index-tip lead over the middle tip (or DIP) along `forward`; nil when neither is reported.
        public var lead: Double?
        /// True when `lead` was measured against the middle tip, false when against its DIP.
        public var leadAgainstTip: Bool
        /// True when the index PIP and tip are reported but neither the middle DIP nor its tip.
        public var indexAlone = false
        /// Index-tip minus middle-tip reach along the mean finger direction; nil without a middle tip.
        public var pairReachGap: Double?
        /// Index–middle tip distance across the mean finger direction (reach differences do not count).
        public var pairSpread: Double?
        /// The smaller of the index and middle tip reaches.
        public var pairExtension: Double?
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

    /// True when `m` shows the index finger extended and leading the middle finger (and not two fingers spread apart).
    public func isOneFinger(_ m: Measurement) -> Bool {
        guard !isTwoFingers(m) else { return false }
        // An extended middle finger is in plain view; one whose end Vision does not report is bent under the hand.
        guard let lead = m.lead else { return m.indexAlone && m.indexExtension >= parameters.minExtensionAlone }
        let margin = m.leadAgainstTip ? parameters.minLeadMargin : parameters.minLeadMarginWithoutTips
        return m.indexExtension >= parameters.minExtension && lead >= margin
    }

    /// True when `m` shows index and middle extended side by side and spread apart.
    public func isTwoFingers(_ m: Measurement) -> Bool {
        guard let gap = m.pairReachGap, let spread = m.pairSpread, let ext = m.pairExtension else { return false }
        return gap <= parameters.maxPairReachGap && gap >= -parameters.maxPairReachTrail
            && spread >= parameters.minPairSpread && ext >= parameters.minExtension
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

    /// True when `m` can decide whether a hand is still in `role`: the joints that role is judged by were reported, or
    /// the index finger is clearly not extended.
    public func decides(_ role: HandRole, _ m: Measurement) -> Bool {
        if m.indexExtension < parameters.minExtension { return true }
        if role == .pointing(fingers: [.index, .middle]) { return m.pairSpread != nil }
        return m.lead != nil
    }

    /// Pixel-space tips a gesture should follow for a hand pointing with `fingers`, in finger order: every finger's
    /// tip, or none unless all of them are reported (a lone tip of a two-finger hand must not pan).
    public func trackedTips(for fingers: [Finger], in hand: HandObservation, imageSize: Vec2) -> [Vec2] {
        let tips = fingers.compactMap { HandMetrics.pixel($0.tip, hand, imageSize) }
        return tips.count == fingers.count ? tips : []
    }

    /// Measures `hand` from its index and middle joints; nil without an index tip (or with its label on the PIP), a base
    /// to measure it from, and a hand scale.
    public static func measure(_ hand: HandObservation, imageSize: Vec2) -> Measurement? {
        func px(_ joint: HandJoint) -> Vec2? { HandMetrics.pixel(joint, hand, imageSize) }
        guard let indexTip = px(.indexTip), let scale = pointingScale(hand, imageSize: imageSize),
            let indexBase = base(of: .index, in: hand, imageSize: imageSize)
        else { return nil }
        let reach = indexTip - indexBase
        guard reach.length > 1e-6 else { return nil }
        // Vision put the tip label on the PIP: nothing to judge the finger by.
        if let pip = px(.indexPIP), indexTip.distance(to: pip) < maxTipLabelOnPIP * scale { return nil }
        let forward = reach.normalized
        // A bent index finger shortens the scale too: measure its extension against the knuckle gap when that is larger.
        let extensionScale = max(scale, knuckleGapScale(hand, imageSize: imageSize) ?? 0)
        let bent = isBent(.index, base: indexBase, tip: indexTip, hand: hand, imageSize: imageSize)
        var m = Measurement(
            forward: forward, scale: scale, indexExtension: bent ? 0 : reach.length / extensionScale,
            leadAgainstTip: false)
        if let other = px(.middleTip) {
            m.lead = (indexTip - other).dot(forward) / scale
            m.leadAgainstTip = true
            // The fingers' mean direction splits their spread from their reach difference.
            let middleBase = base(of: .middle, in: hand, imageSize: imageSize) ?? indexBase
            let sum = forward + (other - middleBase).normalized
            let axis = sum.length > 1e-6 ? sum.normalized : forward
            m.pairReachGap = (indexTip - other).dot(axis) / scale
            m.pairSpread = abs((indexTip - other).cross(axis)) / scale
            let middleBent = isBent(.middle, base: middleBase, tip: other, hand: hand, imageSize: imageSize)
            let middleExtension = middleBent ? 0 : (other - indexBase).dot(forward) / extensionScale
            m.pairExtension = min(m.indexExtension, middleExtension)
        } else if let other = px(.middleDIP) {
            m.lead = (indexTip - other).dot(forward) / scale
        } else {
            m.indexAlone = px(.indexPIP) != nil
        }
        return m
    }

    /// Hand scale (≈ knuckle width, pixels) from the index and middle fingers only: the mean of what the index–middle
    /// knuckle gap and the index finger's length give (either alone when the other is missing), else the wrist → index
    /// knuckle distance; nil when none is reported.
    static func pointingScale(_ hand: HandObservation, imageSize: Vec2) -> Double? {
        let gap = knuckleGapScale(hand, imageSize: imageSize)
        let length = indexLength(hand, imageSize: imageSize).map { $0 / extendedLength(.index) }
        let scale: Double?
        if let gap, let length {
            scale = (gap + length) / 2
        } else {
            scale = gap ?? length ?? metacarpalScale(hand, imageSize: imageSize)
        }
        return scale.flatMap { $0 > 1e-6 && $0.isFinite ? $0 : nil }
    }

    /// Knuckle width from the index–middle knuckle gap (a third of it).
    private static func knuckleGapScale(_ hand: HandObservation, imageSize: Vec2) -> Double? {
        guard let i = HandMetrics.pixel(.indexMCP, hand, imageSize),
            let m = HandMetrics.pixel(.middleMCP, hand, imageSize)
        else { return nil }
        return i.distance(to: m) * 3
    }

    /// Index knuckle → tip distance (pixels).
    private static func indexLength(_ hand: HandObservation, imageSize: Vec2) -> Double? {
        guard let tip = HandMetrics.pixel(.indexTip, hand, imageSize),
            let base = base(of: .index, in: hand, imageSize: imageSize)
        else { return nil }
        return base.distance(to: tip)
    }

    /// Knuckle width from the wrist → index knuckle distance (the wrist is often off the frame on Desk View).
    private static func metacarpalScale(_ hand: HandObservation, imageSize: Vec2) -> Double? {
        guard let wrist = HandMetrics.pixel(.wrist, hand, imageSize),
            let knuckle = HandMetrics.pixel(.indexMCP, hand, imageSize)
        else { return nil }
        return wrist.distance(to: knuckle) * knuckleWidthPerMetacarpal
    }

    /// Knuckle (MCP) of `finger`, or where it would be on the line through the PIP and the tip of a straight finger.
    private static func base(of finger: Finger, in hand: HandObservation, imageSize: Vec2) -> Vec2? {
        if let mcp = HandMetrics.pixel(finger.joints[0], hand, imageSize) { return mcp }
        guard let pip = HandMetrics.pixel(finger.joints[1], hand, imageSize),
            let tip = HandMetrics.pixel(finger.tip, hand, imageSize)
        else { return nil }
        return pip + (pip - tip) * proximalPerDistal
    }

    /// Whether `finger` is folded back or its tip lies behind its DIP (a bent finger, or a tip label on another joint).
    private static func isBent(
        _ finger: Finger, base: Vec2, tip: Vec2, hand: HandObservation, imageSize: Vec2
    ) -> Bool {
        let reach = tip - base
        guard reach.length > 1e-6 else { return true }
        let forward = reach.normalized
        if let pip = HandMetrics.pixel(finger.joints[1], hand, imageSize),
            (pip - base).dot(forward) < minProximalShare * reach.length
        {
            return true
        }
        guard let dip = HandMetrics.pixel(finger.joints[2], hand, imageSize) else { return false }
        return (tip - dip).dot(forward) < 0
    }

    /// An index tip closer than this (knuckle widths) to its own PIP is a misplaced label.
    static let maxTipLabelOnPIP = 0.1

    /// A finger whose PIP lies less than this share of the way from the knuckle to the tip is folded.
    static let minProximalShare = 0.1

    /// Proximal phalanx length / (PIP → tip) of a straight finger.
    static let proximalPerDistal = 0.85

    /// Knuckle width ≈ wrist → index MCP distance × this (adult proportions).
    static let knuckleWidthPerMetacarpal = 0.65

    // MARK: - Whole-hand geometry (pen grip only)

    /// Number of long (non-thumb) fingers whose tips reach at least `minExtension` knuckle widths ahead of the
    /// knuckle line (0 when the hand cannot be measured). Used by the pen-grip classifier, never by pan or zoom.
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
