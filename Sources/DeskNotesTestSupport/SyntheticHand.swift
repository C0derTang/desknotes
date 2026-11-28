import DeskNotesCore
import Foundation

/// Anatomical landmark geometry for synthetic right hands seen from above (back of the hand toward the camera).
///
/// Hand-local frame: wrist at the origin, x right, y down, fingers pointing toward −y at rotation 0,
/// 1 unit = hand length (wrist → middle tip of an open palm). The thumb is on the −x side.
public enum SyntheticHand {
    /// Confidence reported for every ground-truth landmark.
    public static let landmarkConfidence: Float = 0.9

    /// Landmarks in hand-local units for `pose`.
    public static func localLandmarks(_ pose: SyntheticHandPose) -> [HandJoint: Vec2] {
        let norm = 1 / rawLandmarks(.openPalm)[.middleTip]!.length
        return rawLandmarks(pose).mapValues { $0 * norm }
    }

    /// Landmarks in pixel space for a hand placed at `anchor` (image-space wrist) with `rotation` and `scale`.
    public static func pixelLandmarks(
        pose: SyntheticHandPose, anchor: Vec2, rotation: Double, scale: Double, imageSize: Vec2
    ) -> [HandJoint: Vec2] {
        let origin = anchor * imageSize
        return localLandmarks(pose).mapValues { origin + rotate($0, by: rotation) * scale }
    }

    /// Ground-truth observation (image space, top-left origin) for a placed hand.
    public static func observation(_ placement: SyntheticHandPlacement, imageSize: Vec2) -> HandObservation {
        let pixels = pixelLandmarks(
            pose: placement.pose, anchor: placement.anchor, rotation: placement.rotation, scale: placement.scale,
            imageSize: imageSize)
        let joints = pixels.mapValues { JointPoint(location: $0 / imageSize, confidence: landmarkConfidence) }
        return HandObservation(chirality: .right, joints: joints, confidence: landmarkConfidence)
    }

    /// Pen-grip hand holding `pen`: thumb and index tips pinch the pen's grip point and the pen leaves between
    /// them toward the tip. `scale` = hand length in pixels.
    public static func penGripPlacement(for pen: PenSpec, scale: Double, imageSize: Vec2) -> SyntheticHandPlacement {
        let norm = 1 / rawLandmarks(.openPalm)[.middleTip]!.length
        let localTipToGrip = -penGripPenDirection
        let rotation = pen.axisAngle - atan2(localTipToGrip.y, localTipToGrip.x)
        let gripPx = pen.gripPixel(imageSize: imageSize)
        let wristPx = gripPx - rotate(penGripPinch * norm, by: rotation) * scale
        return (pose: .penGrip, anchor: wristPx / imageSize, rotation: rotation, scale: scale)
    }

    /// Placement whose landmark `joint` lands exactly at `target` (image space).
    public static func placement(
        pose: SyntheticHandPose, joint: HandJoint, at target: Vec2, rotation: Double, scale: Double,
        imageSize: Vec2
    ) -> SyntheticHandPlacement {
        let local = localLandmarks(pose)[joint]!
        return placement(
            pose: pose, localPoint: local, at: target, rotation: rotation, scale: scale, imageSize: imageSize)
    }

    /// Placement whose fingertip midpoint (index + middle tips) lands at `target` (image space).
    public static func twoFingerPlacement(
        spread: Double, center target: Vec2, rotation: Double, scale: Double, imageSize: Vec2
    ) -> SyntheticHandPlacement {
        let pose = SyntheticHandPose.twoFinger(spread: spread)
        let lm = localLandmarks(pose)
        let mid = (lm[.indexTip]! + lm[.middleTip]!) / 2
        return placement(
            pose: pose, localPoint: mid, at: target, rotation: rotation, scale: scale, imageSize: imageSize)
    }

    // MARK: - Geometry

    /// Pen-grip pinch point in raw (un-normalized) local units.
    static let penGripPinch = Vec2(-0.27, -0.56)
    /// Pen direction from the grip toward the tip in the local frame (forward-left, like right-hand writing).
    static let penGripPenDirection = Vec2(-0.45, -0.89).normalized

    static func rotate(_ v: Vec2, by angle: Double) -> Vec2 {
        let c = cos(angle)
        let s = sin(angle)
        return Vec2(v.x * c - v.y * s, v.x * s + v.y * c)
    }

    private static func placement(
        pose: SyntheticHandPose, localPoint: Vec2, at target: Vec2, rotation: Double, scale: Double,
        imageSize: Vec2
    ) -> SyntheticHandPlacement {
        let wristPx = target * imageSize - rotate(localPoint, by: rotation) * scale
        return (pose: pose, anchor: wristPx / imageSize, rotation: rotation, scale: scale)
    }

    private struct Digit {
        var base: Vec2
        var length: Double
        var fractions: (Double, Double, Double)
    }

    private static let thumb = Digit(base: Vec2(-0.14, -0.16), length: 0.45, fractions: (0.42, 0.31, 0.27))
    private static let index = Digit(base: Vec2(-0.12, -0.50), length: 0.42, fractions: (0.47, 0.30, 0.23))
    private static let middle = Digit(base: Vec2(0.0, -0.52), length: 0.48, fractions: (0.47, 0.30, 0.23))
    private static let ring = Digit(base: Vec2(0.11, -0.50), length: 0.45, fractions: (0.47, 0.30, 0.23))
    private static let little = Digit(base: Vec2(0.20, -0.45), length: 0.35, fractions: (0.47, 0.30, 0.23))

    private static let curled = (1.4, 1.6, 1.15)

    /// Forward kinematics seen from above: `angle` turns the finger from straight up toward +x; flexion
    /// foreshortens each segment by the cosine of the accumulated curl (past 90° the segment folds back).
    private static func chain(_ f: Digit, angle: Double, flex: (Double, Double, Double)) -> [Vec2] {
        let dir = Vec2(sin(angle), -cos(angle))
        var points = [f.base]
        var curl = flex.0
        var p = f.base + dir * (f.length * f.fractions.0 * cos(curl))
        points.append(p)
        curl += flex.1
        p += dir * (f.length * f.fractions.1 * cos(curl))
        points.append(p)
        curl += flex.2
        p += dir * (f.length * f.fractions.2 * cos(curl))
        points.append(p)
        return points
    }

    /// Joints along a bowed arc from `base` to `tip` (used for fingers that must reach a pinch point).
    private static func arc(_ f: Digit, to tip: Vec2, bulge: Vec2) -> [Vec2] {
        let t1 = f.fractions.0
        let t2 = f.fractions.0 + f.fractions.1
        let p1 = Vec2.lerp(f.base, tip, t1) + bulge * sin(Double.pi * t1)
        let p2 = Vec2.lerp(f.base, tip, t2) + bulge * sin(Double.pi * t2)
        return [f.base, p1, p2, tip]
    }

    private static func rawLandmarks(_ pose: SyntheticHandPose) -> [HandJoint: Vec2] {
        var thumbPts: [Vec2]
        var indexPts: [Vec2]
        var middlePts: [Vec2]
        var ringPts: [Vec2]
        var littlePts: [Vec2]
        switch pose {
        case .openPalm:
            thumbPts = chain(thumb, angle: -0.95, flex: (0.05, 0.1, 0.1))
            indexPts = chain(index, angle: -0.10, flex: (0.04, 0.05, 0.05))
            middlePts = chain(middle, angle: 0.0, flex: (0.04, 0.05, 0.05))
            ringPts = chain(ring, angle: 0.09, flex: (0.04, 0.05, 0.05))
            littlePts = chain(little, angle: 0.20, flex: (0.04, 0.05, 0.05))
        case .fist:
            thumbPts = chain(thumb, angle: 1.0, flex: (0.15, 0.3, 0.2))
            indexPts = chain(index, angle: -0.05, flex: curled)
            middlePts = chain(middle, angle: 0.0, flex: curled)
            ringPts = chain(ring, angle: 0.05, flex: curled)
            littlePts = chain(little, angle: 0.12, flex: curled)
        case .point:
            thumbPts = chain(thumb, angle: 0.5, flex: (0.15, 0.35, 0.3))
            indexPts = chain(index, angle: -0.05, flex: (0.03, 0.05, 0.05))
            middlePts = chain(middle, angle: 0.0, flex: curled)
            ringPts = chain(ring, angle: 0.05, flex: curled)
            littlePts = chain(little, angle: 0.12, flex: curled)
        case .twoFinger(let spread):
            let a = twoFingerAngle(forSpread: spread)
            thumbPts = chain(thumb, angle: 0.8, flex: (0.15, 0.35, 0.3))
            indexPts = chain(index, angle: -a, flex: (0.03, 0.05, 0.05))
            middlePts = chain(middle, angle: a, flex: (0.03, 0.05, 0.05))
            ringPts = chain(ring, angle: 0.05, flex: curled)
            littlePts = chain(little, angle: 0.12, flex: curled)
        case .penGrip:
            let u = penGripPenDirection
            let side = Vec2(-u.y, u.x)  // perpendicular on the +x (index) side of the pen
            let indexTip = penGripPinch + side * 0.028 + u * 0.01
            let thumbTip = penGripPinch - side * 0.028 - u * 0.02
            indexPts = arc(index, to: indexTip, bulge: Vec2(0.52, -0.85) * 0.10)
            thumbPts = arc(thumb, to: thumbTip, bulge: Vec2(-0.93, 0.37) * 0.05)
            middlePts = chain(middle, angle: -0.35, flex: (0.9, 1.0, 0.5))
            ringPts = chain(ring, angle: -0.15, flex: (1.25, 1.5, 1.0))
            littlePts = chain(little, angle: -0.05, flex: (1.3, 1.5, 1.0))
        }
        var out: [HandJoint: Vec2] = [.wrist: .zero]
        let fingers: [(Finger, [Vec2])] = [
            (.thumb, thumbPts), (.index, indexPts), (.middle, middlePts), (.ring, ringPts), (.little, littlePts),
        ]
        for (finger, pts) in fingers {
            for (joint, p) in zip(finger.joints, pts) { out[joint] = p }
        }
        return out
    }

    /// Raw index/middle tip distance for symmetric splay angle `a`.
    private static func twoFingerTipDistance(_ a: Double) -> Double {
        let i = chain(index, angle: -a, flex: (0.03, 0.05, 0.05))[3]
        let m = chain(middle, angle: a, flex: (0.03, 0.05, 0.05))[3]
        return i.distance(to: m)
    }

    /// Splay angle whose fingertip distance equals `spread` hand lengths (clamped to the reachable range).
    private static func twoFingerAngle(forSpread spread: Double) -> Double {
        let norm = 1 / chain(middle, angle: 0, flex: (0.04, 0.05, 0.05))[3].length
        let target = spread / norm
        var lo = -0.12
        var hi = 0.9
        if target <= twoFingerTipDistance(lo) { return lo }
        if target >= twoFingerTipDistance(hi) { return hi }
        for _ in 0..<40 {
            let mid = (lo + hi) / 2
            if twoFingerTipDistance(mid) < target { lo = mid } else { hi = mid }
        }
        return (lo + hi) / 2
    }
}
