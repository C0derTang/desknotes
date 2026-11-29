import DeskNotesCore
import Foundation

/// Synthetic writing frames modeled on real Desk View recordings, with Vision-like landmark errors.
///
/// What the real 960×720 frames look like, and how it is reproduced:
/// - lined notebook paper (`DeskTexture.linedPaper`) with handwriting on the current and the previous line;
/// - a large writing hand (palm 270–340 px) reaching in from the bottom right, back of the hand to the camera,
///   its fingers pointing up-left while the pen leaves the fingers almost straight up (grip → tip 78–102° above
///   the horizontal, the hand rotated 45–65° counter-clockwise from the pen), the wrist at or below the frame edge;
/// - a gel pen (gray body 12–16 px, a long dark tapered nib of 2.2–2.8 body widths) whose visible part beyond
///   the fingers is 0.6–0.8 palm sizes long (pinch to tip); its shadow meets the tip at contact and diverges toward the grip;
/// - a big soft hand shadow up and to the right (hand 35–50 mm above the paper, very soft penumbra), or, for odd
///   seeds, a hard lamp shadow (18–28 mm, sharp edges right next to the pen);
/// - the notebook's red margin line running through the pen's search area (25–70 px left of the first tip);
/// - heavy optical blur (σ 1.4–2 px), sensor noise and, in half of the scenes, motion blur up to 8 px.
///
/// Grip variety (`Variant`, default the recorded writer): the pen out from under the index fingertip, between thumb
/// and index on top of the fingers (no skin exit along the pen), or resting along the middle finger; light to very
/// dark skin; gray, black, blue, white or red pens.
///
/// Landmark errors (Vision on real frames): a common offset of up to 20 px, per-joint jitter (σ = 3% of the palm),
/// thumb and index tips lagging 0.05–0.2 palm sizes back toward the wrist (the visible pinch is hidden), joints
/// beyond the bottom edge clamped to it with confidence 0.15–0.4, and in 30% of the scenes no usable thumb tip.
public enum RealLikeScenes {
    /// One rendered scene with its ground truth.
    public struct Scene: Sendable {
        /// The frame with the perturbed (Vision-like) landmarks.
        public var frame: FrameInput
        /// Pixel-space pen tip (nil without a pen).
        public var trueTip: Vec2?
        /// True palm size in pixels.
        public var palm: Double
        /// True when the pen touches the paper.
        public var touching: Bool
        /// The rendered spec.
        public var spec: SceneSpec
    }

    /// What the hand does.
    public enum Kind: Sendable {
        /// Writing grip with the pen on the paper.
        case writing
        /// Writing grip with the pen lifted 3–8 mm.
        case hovering
        /// No pen: a flat open hand, a pointing hand or a fist in the same place (navigation / resting hands).
        case noPen
    }

    /// How the pen leaves the writing hand.
    public enum Grip: String, Sendable, CaseIterable {
        /// Out from under the index fingertip (the recorded grip): a visible skin exit.
        case underIndex
        /// Between thumb and index, lying on top of the fingers: no skin exit along the pen.
        case betweenThumbAndIndex
        /// Resting along the middle finger, which runs on under the pen past the pinch.
        case alongMiddleFinger
    }

    /// Grip style, skin tone and pen color of a scene (nil = the recorded writer's).
    public struct Variant: Sendable {
        /// How the pen leaves the hand.
        public var grip: Grip
        /// Skin color (nil = the default medium tone).
        public var skin: SyntheticColor?
        /// Pen body color (nil = the recorded gray gel pen, 95–125 gray).
        public var penBody: SyntheticColor?

        /// Creates a variant.
        public init(grip: Grip = .underIndex, skin: SyntheticColor? = nil, penBody: SyntheticColor? = nil) {
            self.grip = grip
            self.skin = skin
            self.penBody = penBody
        }

        /// The recorded writer: pen under the index fingertip, medium skin, gray gel pen.
        public static let recorded = Variant()
    }

    /// Skin tones for grip-variety scenes: light, medium, dark, very dark.
    public static let skinTones: [SyntheticColor] = [(232, 190, 165), (168, 120, 96), (112, 74, 54), (74, 50, 38)]
    /// Pen bodies for grip-variety scenes: gray gel, black, blue, white, red.
    public static let penBodies: [SyntheticColor] = [
        (110, 98, 96), (30, 30, 34), (40, 70, 170), (226, 226, 220), (185, 45, 45),
    ]

    /// Variant with `grip` for scene `index`: skin tones and pen bodies cycle (`skinTones[index % 4]`,
    /// `penBodies[index % 5]`), so any 20 consecutive indices cover every combination.
    public static func variant(_ grip: Grip, index: Int) -> Variant {
        let i = max(index, 0)
        return Variant(grip: grip, skin: skinTones[i % skinTones.count], penBody: penBodies[i % penBodies.count])
    }

    static let size = Vec2(960, 720)

    /// Palm size per pixel of hand scale for the synthetic pen-grip hand.
    static let palmPerScale: Double = {
        let pen = PenSpec(tip: Vec2(0.5, 0.4))
        let placement = SyntheticHand.penGripPlacement(for: pen, scale: 100, imageSize: size)
        let hand = SyntheticHand.observation(placement, imageSize: size)
        return HandMetrics.palmSize(hand, imageSize: size)! / 100
    }()

    /// Writing speed along the line, px per frame (~90 px/s at 30 fps).
    public static let writingSpeed = 3.0

    /// Deterministic scene for `seed`. `frame` > 0 continues the same scene as a writing sequence: the hand and pen
    /// move right along the line by `writingSpeed` px per frame (timestamp `frame` / 30 s), the current stroke
    /// grows, and landmark jitter, sensor noise and motion blur (along the motion) are drawn per frame.
    /// `variant` changes the grip, skin tone and pen color only (the rest of the scene is the same for a seed).
    public static func make(seed: UInt64, kind: Kind = .writing, frame: Int = 0, variant: Variant = .recorded) -> Scene
    {
        var rng = SeededRandom(seed: SeededRandom.mix(seed &* 0x2545_F491 &+ 0xD35C))
        var frameRng = SeededRandom(seed: SeededRandom.mix(seed &* 0x9E37_79B9 &+ UInt64(frame) &* 0x632B_E5AB))
        func uniform(_ a: Double, _ b: Double) -> Double { a + (b - a) * rng.nextUnit() }
        let degree = Double.pi / 180

        let palm = uniform(270, 340)
        let scale = palm / palmPerScale
        let start = Vec2(uniform(220, 560), uniform(250, 380))
        let tip = start + Vec2(writingSpeed * Double(frame), 0)
        // Grip → tip direction, 78–102° above the horizontal (pens point away from the writer).
        let up = uniform(-102, -78) * degree
        let axisAngle = up + Double.pi
        let axis = Vec2(cos(axisAngle), sin(axisAngle))
        let length = palm * uniform(0.6, 0.8)
        let width = uniform(12, 16)
        let gray = uniform(95, 125)
        let body: SyntheticColor = variant.penBody ?? (UInt8(gray), UInt8(gray - 12), UInt8(gray - 14))
        let height = kind == .hovering ? uniform(3, 8) : 0
        let grip = tip + axis * length
        // The hand is rotated counter-clockwise from the pen (fingers up-left), pinch at the grip.
        let handAngle = axisAngle - uniform(45, 65) * degree
        let handAxis = Vec2(cos(handAngle), sin(handAngle))
        let handPen = PenSpec(tip: (grip - handAxis * length) / size, axisAngle: handAngle, length: length)
        var placement = SyntheticHand.penGripPlacement(for: handPen, scale: scale, imageSize: size)
        if kind == .noPen {
            let poses: [SyntheticHandPose] = [.openPalm, .point, .fist]
            placement.pose = poses[min(2, Int(rng.nextUnit() * 3))]
        }

        let lightAngle = (-56 + uniform(-15, 15)) * degree
        // Odd seeds: a hard lamp shadow (sharp hand-shadow edges right next to the pen) instead of soft room light.
        let hardShadow = seed % 2 == 1
        let light = LightSpec(
            direction: Vec2(cos(lightAngle), sin(lightAngle)), shadowPixelsPerMM: 1.4,
            shadowStrength: uniform(0.35, 0.5), ambient: uniform(0.92, 1.08),
            penumbraPerPixel: hardShadow ? 0.04 : 0.5)
        let handHeight = hardShadow ? uniform(18, 28) : uniform(35, 50)
        let pen =
            kind == .noPen
            ? nil
            : PenSpec(
                tip: tip / size, height: height, axisAngle: axisAngle, length: length, bodyWidth: width,
                bodyColor: body, gripHeightAboveTip: uniform(45, 65), tailLength: 0,
                nibLength: width * uniform(2.2, 2.8))
        var motion = Vec2.zero
        if frame > 0 {
            motion = Vec2(writingSpeed, 0)
        } else if rng.nextUnit() < 0.5 {
            let a = rng.nextUnit() * 2 * Double.pi
            motion = Vec2(cos(a), sin(a)) * uniform(2, 8)
        }
        var ink = handwriting(endingAt: start, rng: &rng)
        if frame > 0 { ink.append([start / size, tip / size]) }
        let errors = LandmarkErrors(rng: &rng)
        // The notebook's red margin line runs through the pen's search area, 25–70 px left of where writing starts.
        let marginX = start.x - uniform(25, 70)
        // Along the middle finger: the finger runs on under the pen from the pinch toward the tip (and a little to
        // the side away from the thumb).
        var extraSkin: [(a: Vec2, b: Vec2, radius: Double)] = []
        if variant.grip == .alongMiddleFinger && kind != .noPen {
            let side = axis.perpendicular * (0.03 * palm)
            extraSkin.append((grip - axis * (0.05 * length) + side, grip - axis * (0.35 * length) + side, 0.065 * palm))
        }
        let spec = SceneSpec(
            desk: .linedPaper(seed: seed, marginX: marginX), light: light, pen: pen, hands: [placement],
            inkStrokes: ink, noiseSigma: uniform(2.5, 3.5), seed: seed &+ UInt64(frame) &* 7919,
            handHeightMM: handHeight,
            blurSigma: uniform(1.4, 2.0), penMotion: motion, penUnderIndexFinger: variant.grip == .underIndex,
            skinColor: variant.skin, extraSkin: extraSkin)
        let rendered = SceneRenderer.render(spec)
        let hand = errors.apply(rendered.hands[0], palm: palm, rng: &frameRng)
        let input = FrameInput(timestamp: Double(frame) / 30, image: rendered.image, luma: rendered.luma, hands: [hand])
        return Scene(
            frame: input, trueTip: pen.map { _ in rendered.trueTip! * size }, palm: palm,
            touching: rendered.penTouching, spec: spec)
    }

    /// Handwriting on the ruled line through `tip` (words left of it, the last one ending at the tip) and on the
    /// line above, in image space.
    static func handwriting(endingAt tip: Vec2, rng: inout SeededRandom) -> [[Vec2]] {
        var strokes: [[Vec2]] = []
        func word(from a: Double, to b: Double, baseline: Double, settleAt end: Double? = nil) -> [Vec2] {
            var points: [Vec2] = []
            var x = a
            let amplitude = 3 + rng.nextUnit() * 4
            let phase = rng.nextUnit() * 6
            while x <= b {
                // The stroke being written runs along the baseline into the tip.
                let settle = end.map { min(1, max(0, ($0 - x) / 12)) } ?? 1
                let y = baseline - settle * (amplitude * abs(sin(x / 4 + phase)) + (rng.nextUnit() - 0.5) * 1.5)
                points.append(Vec2(x, y) / size)
                x += 2
            }
            return points
        }
        var x = tip.x - 180 - rng.nextUnit() * 40
        while x < tip.x - 40 {
            let length = 20 + rng.nextUnit() * 35
            strokes.append(word(from: x, to: min(x + length, tip.x - 40), baseline: tip.y))
            x += length + 8 + rng.nextUnit() * 10
        }
        var last = word(from: tip.x - 32, to: tip.x - 2, baseline: tip.y, settleAt: tip.x)
        last.append(tip / size)
        strokes.append(last)
        let above = tip.y - 26
        x = tip.x - 200
        while x < tip.x + 120 {
            let length = 20 + rng.nextUnit() * 40
            strokes.append(word(from: x, to: x + length, baseline: above))
            x += length + 8 + rng.nextUnit() * 12
        }
        return strokes
    }

    /// Per-scene Vision-like landmark errors (see the type documentation); per-frame jitter comes from `apply`.
    struct LandmarkErrors {
        var offset: Vec2
        var lag: Double
        var dropThumb: Bool

        init(rng: inout SeededRandom) {
            let angle = rng.nextUnit() * 2 * Double.pi
            offset = Vec2(cos(angle), sin(angle)) * (rng.nextUnit() * 20)
            lag = 0.05 + rng.nextUnit() * 0.15
            dropThumb = rng.nextUnit() < 0.3
        }

        func apply(_ hand: HandObservation, palm: Double, rng: inout SeededRandom) -> HandObservation {
            var out = hand
            let wrist = hand.joints[.wrist]!.location * size
            // Fixed joint order (dictionary order is not deterministic), so the scene is reproducible.
            for joint in HandJoint.allCases {
                guard let point = hand.joints[joint] else { continue }
                var p = point.location * size + offset + Vec2(rng.nextGaussian(), rng.nextGaussian()) * (0.03 * palm)
                var confidence = Float(0.45 + rng.nextUnit() * 0.4)
                if joint == .thumbTip || joint == .indexTip { p += (wrist - p).normalized * (lag * palm) }
                if joint == .thumbTip && dropThumb { confidence = Float(0.05 + rng.nextUnit() * 0.2) }
                if p.y > size.y - 2 || p.x < 2 || p.x > size.x - 2 {
                    p = Vec2(min(max(p.x, 2), size.x - 2), min(p.y, size.y - 2))
                    confidence = Float(0.15 + rng.nextUnit() * 0.25)
                }
                out.joints[joint] = JointPoint(location: p / size, confidence: confidence)
            }
            out.confidence = 1
            return out
        }
    }
}
