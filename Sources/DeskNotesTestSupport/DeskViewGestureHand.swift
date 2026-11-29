import DeskNotesCore
import Foundation

/// Gesture poses as real users make them on the Desk View: hand flat on the paper, back of the hand to the camera.
public enum DeskViewGesturePose: Sendable, Equatable {
    /// One finger: index extended and leading; middle, ring and little half-bent and resting on the desk (from above
    /// they look shorter, not curled); thumb tucked under the hand.
    case pointResting
    /// Four fingers extended and held together (tips converge slightly), thumb alongside: no leading finger.
    case flat
    /// Four fingers extended and fanned out; `spread` = sideways index–middle tip distance in knuckle widths
    /// (≈ 0.25 for a flat hand, 0.4–0.6 for a deliberate spread). The thumb is spread too.
    case spread(Double)
}

/// What Vision does to real Desk View hands, applied when turning a `DeskViewGestureHand` into an observation.
public struct DeskViewArtifacts: Sendable {
    /// Landmark noise σ in knuckle widths (independent per joint and frame).
    public var jitter: Double
    /// Wrist confidence: the wrist is below the frame edge, so Vision reports it below the 0.3 usage threshold.
    public var wristConfidence: Float
    /// Joints Vision did not report this frame.
    public var dropped: Set<HandJoint>
    /// Vision put the thumb-tip label on the index tip and reported no index tip (the real thumb is hidden).
    public var thumbLabelOnIndexTip: Bool

    /// Creates artifacts; defaults match the real clips (small jitter, wrist off-frame, nothing dropped).
    public init(
        jitter: Double = 0.02, wristConfidence: Float = 0.15, dropped: Set<HandJoint> = [],
        thumbLabelOnIndexTip: Bool = false
    ) {
        self.jitter = jitter
        self.wristConfidence = wristConfidence
        self.dropped = dropped
        self.thumbLabelOnIndexTip = thumbLabelOnIndexTip
    }
}

/// A real-like gesture hand placed in a 960×720-style Desk View frame (pixel space).
///
/// Hand-local frame: unit = knuckle width (index MCP → little MCP), `s` across the knuckles (index side negative for
/// a right hand), `f` forward toward the fingertips. Proportions follow Vision landmarks on real clips: index MCP →
/// tip ≈ 1.6 knuckle widths, the wrist ≈ 1.3 behind the knuckles.
public struct DeskViewGestureHand: Sendable {
    /// Hand pose.
    public var pose: DeskViewGesturePose
    /// Knuckle (MCP) centroid, pixel space.
    public var knuckles: Vec2
    /// Knuckle width in pixels (≈ 300–400 at 960×720 on real Desk View clips).
    public var knuckleWidth: Double
    /// Radians; 0 = fingers point up the image (away from the user), positive turns them toward +x.
    public var rotation: Double
    /// Right hands have the thumb on the −x side at rotation 0.
    public var chirality: Chirality

    /// Creates a hand.
    public init(
        pose: DeskViewGesturePose, knuckles: Vec2, knuckleWidth: Double = 340, rotation: Double = -0.35,
        chirality: Chirality = .right
    ) {
        self.pose = pose
        self.knuckles = knuckles
        self.knuckleWidth = knuckleWidth
        self.rotation = rotation
        self.chirality = chirality
    }

    /// All 21 landmarks in pixel space (ground truth, before artifacts).
    public func pixelJoints() -> [HandJoint: Vec2] {
        let mirror = chirality == .left ? -1.0 : 1.0
        let forward = Vec2(sin(rotation), -cos(rotation))
        let across = Vec2(cos(rotation), sin(rotation))
        return Self.localJoints(pose).mapValues { p in
            knuckles + (across * (p.x * mirror) + forward * p.y) * knuckleWidth
        }
    }

    /// Ground-truth tip of `finger` in pixel space.
    public func tip(_ finger: Finger) -> Vec2 { pixelJoints()[finger.tip]! }

    /// Observation in image space (top-left origin) for an image of `imageSize` pixels, with Vision-like artifacts.
    public func observation(
        imageSize: Vec2, artifacts: DeskViewArtifacts = .init(), rng: inout SeededRandom
    ) -> HandObservation {
        let truth = pixelJoints()
        var joints: [HandJoint: JointPoint] = [:]
        // Fixed iteration order keeps the seeded noise reproducible.
        for joint in HandJoint.allCases {
            let noise = Vec2(rng.nextGaussian(), rng.nextGaussian()) * (artifacts.jitter * knuckleWidth)
            guard !artifacts.dropped.contains(joint) else { continue }
            let confidence: Float = joint == .wrist ? artifacts.wristConfidence : 0.9
            joints[joint] = JointPoint(location: (truth[joint]! + noise) / imageSize, confidence: confidence)
        }
        if artifacts.thumbLabelOnIndexTip, let index = joints[.indexTip] {
            joints[.thumbTip] = index
            joints[.indexTip] = nil
        }
        return HandObservation(chirality: chirality, joints: joints, confidence: 0.9)
    }

    // MARK: - Geometry (knuckle widths, s across, f forward)

    private static let mcp: [Finger: Vec2] = [
        .index: Vec2(-0.5, 0.02), .middle: Vec2(-0.17, 0.04), .ring: Vec2(0.17, 0.0), .little: Vec2(0.5, -0.1),
    ]
    private static let length: [Finger: Double] = [.index: 1.6, .middle: 1.75, .ring: 1.65, .little: 1.3]
    private static let fractions = (0.47, 0.3, 0.23)

    /// Finger chain from its MCP along `angle` (radians from forward, positive toward +s); `foreshortening` scales
    /// each phalanx's projected length (1 = straight on the desk, small = bent toward the desk).
    private static func chain(_ f: Finger, angle: Double, foreshortening: (Double, Double, Double)) -> [Vec2] {
        let dir = Vec2(sin(angle), cos(angle))
        let l = length[f]!
        var p = mcp[f]!
        var out = [p]
        for (fraction, shorten) in [
            (fractions.0, foreshortening.0), (fractions.1, foreshortening.1), (fractions.2, foreshortening.2),
        ] {
            p += dir * (l * fraction * shorten)
            out.append(p)
        }
        return out
    }

    private static func localJoints(_ pose: DeskViewGesturePose) -> [HandJoint: Vec2] {
        let straight = (1.0, 1.0, 1.0)
        let resting = (0.8, 0.45, 0.3)
        var chains: [Finger: [Vec2]] = [:]
        var thumb: [Vec2]
        switch pose {
        case .pointResting:
            chains[.index] = chain(.index, angle: -0.04, foreshortening: straight)
            chains[.middle] = chain(.middle, angle: 0.05, foreshortening: resting)
            chains[.ring] = chain(.ring, angle: 0.1, foreshortening: resting)
            chains[.little] = chain(.little, angle: 0.18, foreshortening: resting)
            thumb = [Vec2(-0.45, -0.75), Vec2(-0.62, -0.42), Vec2(-0.66, -0.15), Vec2(-0.6, 0.08)]
        case .flat:
            // Converging so neighbouring tips end ≈ 0.2 knuckle widths apart, as on real clips.
            chains[.index] = chain(.index, angle: 0.08, foreshortening: straight)
            chains[.middle] = chain(.middle, angle: 0.0, foreshortening: straight)
            chains[.ring] = chain(.ring, angle: -0.1, foreshortening: straight)
            chains[.little] = chain(.little, angle: -0.25, foreshortening: straight)
            thumb = [Vec2(-0.45, -0.75), Vec2(-0.7, -0.45), Vec2(-0.78, -0.15), Vec2(-0.75, 0.1)]
        case .spread(let spread):
            // Index tip sideways offset from the middle tip ≈ MCP gap + index length × sin(angle).
            let a = asin(min(max((spread - 0.33) / length[.index]!, -0.5), 0.9))
            chains[.index] = chain(.index, angle: -a, foreshortening: straight)
            chains[.middle] = chain(.middle, angle: 0.0, foreshortening: straight)
            chains[.ring] = chain(.ring, angle: a * 0.8, foreshortening: straight)
            chains[.little] = chain(.little, angle: a * 1.4, foreshortening: straight)
            thumb = [Vec2(-0.45, -0.75), Vec2(-0.85, -0.6), Vec2(-1.1, -0.45), Vec2(-1.3, -0.3)]
        }
        var out: [HandJoint: Vec2] = [.wrist: Vec2(0.05, -1.3)]
        for (joint, p) in zip(Finger.thumb.joints, thumb) { out[joint] = p }
        for (finger, points) in chains {
            for (joint, p) in zip(finger.joints, points) { out[joint] = p }
        }
        return out
    }
}
