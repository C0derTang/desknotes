import DeskNotesCore
import Foundation

/// Synthetic writing for ink capture, posed like the real Desk View writing clip: small handwriting on lined notebook
/// paper (rules and a red margin), a grey pen pointing toward the user, the lamp casting hand and pen shadows up and to
/// the right, pre-existing writing (some close to the new strokes), a mark hidden under the other hand (a resting fist)
/// from the first frame until mid-word, and optionally the page sliding a few pixels while the hand is on it. The clip
/// starts with only the fist on the page and ends with both hands gone and every stroke visible.
public enum InkCaptureScenario {
    /// New handwriting (image pixels at 960×720, page at rest): "helowt"-like strokes about 30 px tall, x-height ≈ 15 px.
    public static let strokesPx: [[Vec2]] = [
        [Vec2(300, 330), Vec2(300, 360)],
        [Vec2(300, 348), Vec2(306, 344), Vec2(311, 348), Vec2(311, 360)],
        [
            Vec2(320, 352), Vec2(330, 350), Vec2(328, 344), Vec2(321, 345), Vec2(319, 353), Vec2(324, 360),
            Vec2(331, 358),
        ],
        [Vec2(340, 328), Vec2(340, 360)],
        [Vec2(352, 346), Vec2(347, 352), Vec2(350, 360), Vec2(357, 360), Vec2(360, 352), Vec2(355, 346)],
        [Vec2(372, 346), Vec2(375, 360), Vec2(380, 350), Vec2(385, 360), Vec2(388, 346)],
        [Vec2(400, 332), Vec2(400, 358), Vec2(404, 360)],
        [Vec2(395, 342), Vec2(406, 342)],
    ]

    /// Writing already on the page (image pixels, page at rest): a word on the line above, and a short dash just below
    /// the new word (inside the pen's track).
    public static let oldStrokesPx: [[Vec2]] = [
        [Vec2(302, 300), Vec2(310, 284), Vec2(318, 300)],
        [Vec2(326, 300), Vec2(334, 286), Vec2(342, 300), Vec2(352, 288)],
        [Vec2(360, 373), Vec2(380, 374)],
    ]

    /// A mark already on the page but hidden under a resting fist until the fist leaves mid-word (image pixels).
    public static let hiddenMarkPx: [Vec2] = [Vec2(420, 352), Vec2(432, 349)]

    /// Desk calibration of the scene: the paper region, slightly keystoned like the real clip.
    public static let mapping = QuadDeskMapping(corners: [
        Vec2(0.04, 0.10), Vec2(0.92, 0.04), Vec2(0.94, 0.97), Vec2(0.05, 0.95),
    ])!

    /// One scene with its ground truth.
    public struct Scene: Sendable {
        public var frames: [ScenarioFrame]
        /// New ink polylines, image space, page at rest (where capture should put them).
        public var newInk: [[Vec2]]
        /// Ink present from the first frame (the old word, the dash and the hidden mark), image space, page at rest.
        public var oldInk: [[Vec2]]
        /// The page offset (pixels) of each frame.
        public var offsets: [Vec2]
    }

    /// The scene: `leadFrames` with only the fist, the script (the first `strokeLimit` strokes), then `tailFrames`
    /// with the hands gone. `slide` is the page offset in pixels reached by the end of the writing (eased in over the
    /// script); `nudge` is a further offset added at fraction `nudgeAt` of the script over `nudgeFrames` frames (the
    /// page knocked by the hand), taken back `returnAfter` frames later when set; `wobble` adds a square wave of that
    /// amplitude flipping sign every `wobblePeriod` frames over the script (the page rocking). With `writes` false the
    /// pen goes through the same motions without leaving ink (`newInk` still holds the word, as the area reference).
    /// `inkOpacity` makes all ink fainter; with `coverFrames` the pen is put away after the word and another hand rests
    /// over its last letters for that many frames before the tail.
    public static func scene(
        seed: UInt64, slide: Vec2 = .zero, nudge: Vec2 = .zero, nudgeFrames: Int = 1, nudgeAt: Double = 0.5,
        returnAfter: Int? = nil, wobble: Vec2 = .zero, wobblePeriod: Int = 4, writes: Bool = true,
        strokeLimit: Int = .max, leadFrames: Int = 10, tailFrames: Int = 24, inkOpacity: Float = 0.92,
        coverFrames: Int = 0
    ) -> Scene {
        let size = Vec2(Double(Scenarios.frameSize.width), Double(Scenarios.frameSize.height))
        let strokes = Array(strokesPx.prefix(max(strokeLimit, 1))).map { $0.map { $0 / size } }
        var script = Scenarios.writingStrokes(strokes: strokes, fps: 30, liftHeightMM: 6, seed: seed)
        guard let first = script.first else { return Scene(frames: [], newInk: [], oldInk: [], offsets: []) }
        // Pose like the real clip: grey pen pointing toward the user, lamp up and to the right.
        for i in script.indices {
            guard var pen = script[i].spec.pen else { continue }
            pen.axisAngle += 1.35 - 0.95
            pen.bodyColor = (r: 150, g: 148, b: 146)
            let persp = pen.length / 90
            script[i].spec.pen = pen
            script[i].spec.hands = [
                SyntheticHand.penGripPlacement(for: pen, scale: Scenarios.handScale * persp, imageSize: size)
            ]
            script[i].spec.light = LightSpec(direction: Vec2(0.6, -0.8), shadowPixelsPerMM: 4)
        }
        // A mark under a resting fist (the other hand) from the first frame; the fist leaves as the "o" begins, so the
        // mark is uncovered right next to the pen's track without ever having been seen before.
        let old = oldStrokesPx.map { $0.map { $0 / size } } + [[hiddenMarkPx[0] / size, hiddenMarkPx[1] / size]]
        let fist = SyntheticHand.placement(
            pose: .fist, joint: .middleMCP, at: (hiddenMarkPx[0] + hiddenMarkPx[1]) / 2 / size + Vec2(18, 0) / size,
            rotation: -Double.pi / 2, scale: Scenarios.handScale, imageSize: size)
        let fistLeaves = script.firstIndex { $0.strokeIndex == 4 } ?? script.count / 2
        for i in 0..<fistLeaves { script[i].spec.hands.append(fist) }
        // Lead-in: the page with only the fist on it (the writing hand comes in hovering).
        var lead = script[0].spec
        lead.pen = nil
        lead.hands = [fist]
        var frames = (0..<leadFrames).map { k -> ScenarioFrame in
            var spec = lead
            spec.seed = first.spec.seed &+ UInt64(7000 + k)
            spec.penMotion = .zero
            return ScenarioFrame(timestamp: 0, spec: spec)
        }
        frames += script
        let scriptStart = leadFrames
        let scriptCount = script.count
        var done = script[script.count - 1].spec
        done.pen = nil
        done.hands = []
        if coverFrames > 0 {
            let at = (strokesPx[strokesPx.count - 2][0] + Vec2(14, 18)) / size
            let cover = SyntheticHand.placement(
                pose: .fist, joint: .middleMCP, at: at, rotation: -Double.pi / 2, scale: Scenarios.handScale,
                imageSize: size)
            for k in 0..<coverFrames {
                var spec = done
                spec.hands = [cover]
                spec.seed = done.seed &+ UInt64(8000 + k)
                frames.append(ScenarioFrame(timestamp: 0, spec: spec))
            }
        }
        for k in 0..<tailFrames {
            var spec = done
            spec.seed = done.seed &+ UInt64(9000 + k)
            frames.append(ScenarioFrame(timestamp: 0, spec: spec))
        }
        var offsets: [Vec2] = []
        let nudgeStart = scriptStart + Int((Double(scriptCount) * nudgeAt).rounded())
        for i in frames.indices {
            frames[i].timestamp = Double(i) / 30
            frames[i].spec.desk = .linedPaper(seed: seed, marginX: 170)
            frames[i].spec.inkStrokes = old + (writes ? frames[i].spec.inkStrokes : [])
            frames[i].spec.inkOpacity = inkOpacity
            let progress = min(max(Double(i - scriptStart) / Double(max(scriptCount - 1, 1)), 0), 1)
            let eased = progress * progress * (3 - 2 * progress)
            var knocked = min(max(Double(i - nudgeStart + 1) / Double(max(nudgeFrames, 1)), 0), 1)
            if let back = returnAfter, i >= nudgeStart + back {
                knocked = 1 - min(max(Double(i - nudgeStart - back + 1) / Double(max(nudgeFrames, 1)), 0), 1)
            }
            var rocking = Vec2.zero
            if i >= scriptStart, i < scriptStart + scriptCount {
                let phase = (i - scriptStart) / max(wobblePeriod, 1)
                rocking = phase % 2 == 0 ? wobble : -wobble
            }
            let offset = slide * eased + nudge * knocked + rocking
            frames[i].spec.deskOffset = offset
            offsets.append(offset)
        }
        return Scene(frames: frames, newInk: strokes, oldInk: old, offsets: offsets)
    }

    /// Accuracy of a captured page raster against the scene's ground truth.
    public struct Score: Sendable {
        /// Captured vs true new-ink mask (page raster pixels within `SceneRenderer` ink radius of a new stroke).
        public var iou: Double
        public var truePixels: Int
        public var capturedPixels: Int
        /// Captured pixels farther than `falseMargin` image pixels beyond the ink radius from every new stroke.
        public var falsePixels: Int
        /// ... of which on or next to pre-existing ink.
        public var falseOnOldInk: Int
        /// `falsePixels / truePixels`.
        public var falseShare: Double
    }

    /// Scores `alpha` (a `width × height` page raster over desk space through `mapping`; ink where > 0).
    public static func score(
        alpha: [UInt8], width: Int, height: Int, scene: Scene, falseMargin: Double = 1.5
    ) -> Score {
        let size = Vec2(Double(Scenarios.frameSize.width), Double(Scenarios.frameSize.height))
        let newSegments = segments(scene.newInk, size: size)
        let oldSegments = segments(scene.oldInk, size: size)
        let radius = inkRadius
        // Only pixels near some ink can be true or on old ink; elsewhere a captured pixel is simply false.
        var lo = Vec2(Double(width), Double(height))
        var hi = Vec2.zero
        for (a, b) in newSegments + oldSegments {
            for q in [a, b] {
                let d = mapping.deskPoint(fromImage: q / size)
                let r = Vec2(d.x * Double(width), d.y * Double(height))
                lo = Vec2(min(lo.x, r.x), min(lo.y, r.y))
                hi = Vec2(max(hi.x, r.x), max(hi.y, r.y))
            }
        }
        let bx0 = max(Int(lo.x) - 12, 0)
        let by0 = max(Int(lo.y) - 12, 0)
        let bx1 = min(Int(hi.x) + 12, width)
        let by1 = min(Int(hi.y) + 12, height)
        var inter = 0
        var union = 0
        var truth = 0
        var captured = 0
        var falsePixels = 0
        var onOld = 0
        for y in 0..<height {
            for x in 0..<width {
                let isCaptured = alpha[y * width + x] > 0
                guard x >= bx0, x < bx1, y >= by0, y < by1 else {
                    if isCaptured {
                        captured += 1
                        union += 1
                        falsePixels += 1
                    }
                    continue
                }
                let desk = Vec2((Double(x) + 0.5) / Double(width), (Double(y) + 0.5) / Double(height))
                let p = mapping.imagePoint(fromDesk: desk) * size
                let dNew = distance(p, newSegments)
                let isTrue = dNew <= radius
                if isTrue { truth += 1 }
                if isCaptured { captured += 1 }
                if isTrue && isCaptured { inter += 1 }
                if isTrue || isCaptured { union += 1 }
                if isCaptured, dNew > radius + falseMargin {
                    falsePixels += 1
                    if distance(p, oldSegments) <= radius + falseMargin { onOld += 1 }
                }
            }
        }
        let iou = Double(inter) / Double(max(union, 1))
        let share = Double(falsePixels) / Double(max(truth, 1))
        return Score(
            iou: iou, truePixels: truth, capturedPixels: captured, falsePixels: falsePixels, falseOnOldInk: onOld,
            falseShare: share)
    }

    /// Pen readings for ink capture from the ground truth, degraded like the real tracker: tip error (Gaussian,
    /// `tipNoise` px per axis), tips missing on `tipDropout` of the frames and pen-down reported on only `downRecall` of
    /// the touching frames (dropped in runs of a few frames). Deterministic for a given `seed`.
    public static func pens(
        _ rendered: [RenderedScene], tipNoise: Double, tipDropout: Double, downRecall: Double, seed: UInt64
    ) -> [InkCapturePen] {
        let size = Vec2(Double(Scenarios.frameSize.width), Double(Scenarios.frameSize.height))
        var rng = SeededRandom(seed: seed ^ 0x1C0F_FEE5)
        var dropTip = 0
        var dropDown = 0
        var out: [InkCapturePen] = []
        for scene in rendered {
            if dropTip == 0, rng.nextUnit() < tipDropout / 3 { dropTip = 3 }
            if dropDown == 0, rng.nextUnit() < (1 - downRecall) / 4 { dropDown = 4 }
            var tip: Vec2?
            if let t = scene.trueTip, dropTip == 0 {
                let noise = Vec2(rng.nextGaussian(), rng.nextGaussian()) * tipNoise
                tip = (t * size + noise) / size
            }
            let down = scene.penTouching && dropDown == 0
            dropTip = max(dropTip - 1, 0)
            dropDown = max(dropDown - 1, 0)
            // No pen in the scene: no pen hand either (another hand resting on the page is not the pen's).
            let hand = scene.hands.isEmpty || scene.trueTip == nil ? nil : 0
            out.append(InkCapturePen(tip: tip, handIndex: hand, down: down, probability: down ? 0.9 : 0.1))
        }
        return out
    }

    /// The renderer's ink stroke radius, pixels.
    public static var inkRadius: Double { SceneRenderer.inkRadius }

    private static func segments(_ strokes: [[Vec2]], size: Vec2) -> [(Vec2, Vec2)] {
        var out: [(Vec2, Vec2)] = []
        for s in strokes where !s.isEmpty {
            let pts = s.map { $0 * size }
            if pts.count == 1 { out.append((pts[0], pts[0])) }
            for i in 1..<max(pts.count, 1) { out.append((pts[i - 1], pts[i])) }
        }
        return out
    }

    private static func distance(_ p: Vec2, _ segments: [(Vec2, Vec2)]) -> Double {
        var best = Double.infinity
        for (a, b) in segments {
            let ab = b - a
            let l2 = ab.lengthSquared
            let t = l2 > 1e-12 ? min(max((p - a).dot(ab) / l2, 0), 1) : 0
            best = min(best, p.distance(to: a + ab * t))
        }
        return best
    }
}
