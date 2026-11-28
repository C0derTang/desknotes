import Foundation

/// Decides which hand joints and bones debug overlays draw, so every overlay filters the same way.
public enum HandSkeleton {
    /// Every bone: wrist to each finger base, along each finger, and across the knuckles.
    public static let bones: [(HandJoint, HandJoint)] = {
        var b: [(HandJoint, HandJoint)] = []
        for finger in Finger.allCases {
            let j = finger.joints
            b.append((.wrist, j[0]))
            for k in 1..<j.count { b.append((j[k - 1], j[k])) }
        }
        b += [(.indexMCP, .middleMCP), (.middleMCP, .ringMCP), (.ringMCP, .littleMCP)]
        return b
    }()

    /// Joints to draw, in `HandJoint.allCases` order: confidence at least `HandMetrics.minJointConfidence`.
    /// Locations slightly outside [0, 1] are kept so the view can clip them; only non-finite locations are dropped.
    public static func drawableJoints(_ hand: HandObservation) -> [(joint: HandJoint, location: Vec2)] {
        HandJoint.allCases.compactMap { joint in
            guard let p = hand.point(joint, minConfidence: HandMetrics.minJointConfidence), isFinite(p) else {
                return nil
            }
            return (joint, p)
        }
    }

    /// Bone segments to draw, in `bones` order: only bones whose both ends are drawable joints.
    public static func drawableBones(_ hand: HandObservation) -> [(from: Vec2, to: Vec2)] {
        bones.compactMap { a, b in
            guard let pa = hand.point(a, minConfidence: HandMetrics.minJointConfidence), isFinite(pa),
                let pb = hand.point(b, minConfidence: HandMetrics.minJointConfidence), isFinite(pb)
            else { return nil }
            return (pa, pb)
        }
    }

    /// Where to anchor a hand's role label (image space): the wrist when drawable, else the centroid of the drawable
    /// joints, else nil when no joint is drawable.
    public static func labelAnchor(_ hand: HandObservation) -> Vec2? {
        if let wrist = hand.point(.wrist, minConfidence: HandMetrics.minJointConfidence), isFinite(wrist) {
            return wrist
        }
        let joints = drawableJoints(hand)
        guard !joints.isEmpty else { return nil }
        return joints.reduce(Vec2.zero) { $0 + $1.location } / Double(joints.count)
    }

    /// Short overlay label for a hand role.
    public static func roleLabel(_ role: HandRole?) -> String {
        switch role {
        case .penGrip: "pen"
        case .pointing(let fingers): "point ×\(fingers.count)"
        case .idle, nil: "idle"
        }
    }

    private static func isFinite(_ p: Vec2) -> Bool { p.x.isFinite && p.y.isFinite }
}
