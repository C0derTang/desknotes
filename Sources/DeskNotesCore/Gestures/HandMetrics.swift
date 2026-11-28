import Foundation

/// Pure geometric hand measurements. Every computation is done in pixel space (image space × `imageSize`).
public enum HandMetrics {
    /// Minimum joint confidence used by all metrics.
    public static let minJointConfidence: Float = 0.3

    /// Palm size in pixels: mean of wrist→indexMCP, wrist→littleMCP, indexMCP→littleMCP distances (robust to missing joints). nil if not computable.
    public static func palmSize(_ hand: HandObservation, imageSize: Vec2) -> Double? {
        let wrist = pixel(.wrist, hand, imageSize)
        let indexMCP = pixel(.indexMCP, hand, imageSize)
        let littleMCP = pixel(.littleMCP, hand, imageSize)
        var sum = 0.0
        var count = 0
        for (a, b) in [(wrist, indexMCP), (wrist, littleMCP), (indexMCP, littleMCP)] {
            guard let a, let b else { continue }
            sum += a.distance(to: b)
            count += 1
        }
        guard count > 0 else { return nil }
        let size = sum / Double(count)
        return size.isFinite && size > 1e-6 ? size : nil
    }

    /// 0 = fully curled … 1 = fully straight, from joint angles along the finger chain (pixel space).
    ///
    /// Two factors are multiplied:
    /// - *straightness*: length-weighted mean cosine of each phalanx's cumulative joint angle relative to the
    ///   finger's base direction (wrist→MCP), less a splay tolerance. Fingers that fold back over the palm score ≤ 0.
    /// - *reach*: projected phalanx-chain length relative to palm size. In the top-down Desk View, flexion toward
    ///   the desk is out of plane, so it mostly shows up as foreshortening rather than an in-plane angle.
    public static func `extension`(of finger: Finger, in hand: HandObservation, imageSize: Vec2) -> Double? {
        let chain = finger.joints.compactMap { pixel($0, hand, imageSize) }
        guard chain.count >= 2, pixel(finger.tip, hand, imageSize) != nil else { return nil }
        let base = pixel(.wrist, hand, imageSize)

        var segments: [Vec2] = []
        for i in 1..<chain.count { segments.append(chain[i] - chain[i - 1]) }
        let totalLength = segments.reduce(0) { $0 + $1.length }
        guard totalLength > 1e-6 else { return 0 }

        // Base direction: the metacarpal (wrist→MCP) when available, else the first phalanx.
        var baseDirection = segments[0].normalized
        if let base, let first = chain.first, base.distance(to: first) > 1e-6 {
            baseDirection = (first - base).normalized
        }
        var weightedCos = 0.0
        for s in segments {
            let len = s.length
            guard len > 1e-9 else { continue }
            let angle = acos(min(max((s / len).dot(baseDirection), -1), 1))
            weightedCos += len * cos(max(0, angle - splayTolerance))
        }
        let straightness = max(0, weightedCos / totalLength)

        var reach = 1.0
        if let palm = palmSize(hand, imageSize: imageSize) {
            reach = min(1, totalLength / (palm * fullLengthRatio(finger)))
        }
        let value = straightness * reach
        return value.isFinite ? min(max(value, 0), 1) : nil
    }

    /// thumbTip–indexTip distance / palmSize.
    public static func pinchRatio(_ hand: HandObservation, imageSize: Vec2) -> Double? {
        guard let thumb = pixel(.thumbTip, hand, imageSize), let index = pixel(.indexTip, hand, imageSize),
            let palm = palmSize(hand, imageSize: imageSize)
        else { return nil }
        let ratio = thumb.distance(to: index) / palm
        return ratio.isFinite ? ratio : nil
    }

    /// Tip-to-MCP distance of a finger relative to palm size (how far the tip reaches out from the knuckle).
    public static func tipReach(of finger: Finger, in hand: HandObservation, imageSize: Vec2) -> Double? {
        guard let base = pixel(finger.joints[0], hand, imageSize), let tip = pixel(finger.tip, hand, imageSize),
            let palm = palmSize(hand, imageSize: imageSize)
        else { return nil }
        let ratio = base.distance(to: tip) / palm
        return ratio.isFinite ? ratio : nil
    }

    /// Stable reference point of the hand in pixel space: the confidence-weighted centroid of every reported joint.
    ///
    /// Weighting (instead of a confidence cut-off or a wrist-first rule) keeps the anchor continuous while joint
    /// confidences hover around a threshold: a real Desk View wrist sits at ~0.3 confidence, extrapolated off the
    /// frame edge, and switching between it and another reference would make the anchor jump.
    public static func anchor(_ hand: HandObservation, imageSize: Vec2) -> Vec2? {
        var sum = Vec2.zero
        var weight = 0.0
        for name in HandJoint.allCases {
            guard let joint = hand.joints[name] else { continue }
            let w = Double(joint.confidence)
            guard w > 0, joint.location.x.isFinite, joint.location.y.isFinite else { continue }
            sum += joint.location * imageSize * w
            weight += w
        }
        guard weight > 1e-6 else { return nil }
        return sum / weight
    }

    /// Angle (radians) a phalanx may deviate from the metacarpal direction and still count as straight: covers
    /// natural finger splay and landmark noise.
    static let splayTolerance = 25.0 * Double.pi / 180

    /// Projected phalanx-chain length (MCP→tip; CMC→tip for the thumb) of a straight finger, as a fraction of
    /// palm size, at which `reach` saturates. Set ~15% below typical adult proportions so straight fingers reach 1.
    static func fullLengthRatio(_ finger: Finger) -> Double {
        switch finger {
        case .thumb: 0.9
        case .index: 0.85
        case .middle: 0.95
        case .ring: 0.9
        case .little: 0.7
        }
    }

    static func pixel(_ joint: HandJoint, _ hand: HandObservation, _ imageSize: Vec2) -> Vec2? {
        guard let p = hand.point(joint, minConfidence: minJointConfidence), p.x.isFinite, p.y.isFinite else {
            return nil
        }
        return p * imageSize
    }
}
