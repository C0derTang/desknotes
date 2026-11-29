import DeskNotesCore
import Foundation

/// A synthetic recording for ink-onset labeling: hand-free blank lead-in, scripted writing, hand-free tail with all
/// ink visible — framed like a real Desk View recording.
public enum InkOnsetScenario {
    /// Short handwriting-like strokes (image space): "l", "c", a crossed "t" and "u". No stroke retraces earlier
    /// ink (where it does, no new ink appears and the touch cannot be labeled from ink onset).
    public static let strokes: [[Vec2]] = [
        [Vec2(0.30, 0.36), Vec2(0.30, 0.48)],
        [Vec2(0.36, 0.42), Vec2(0.33, 0.43), Vec2(0.33, 0.47), Vec2(0.36, 0.48)],
        [Vec2(0.42, 0.37), Vec2(0.42, 0.48), Vec2(0.44, 0.49)],
        [Vec2(0.40, 0.41), Vec2(0.45, 0.41)],
        [Vec2(0.50, 0.42), Vec2(0.50, 0.47), Vec2(0.52, 0.49), Vec2(0.55, 0.47), Vec2(0.55, 0.42)],
    ]

    /// Strokes for `occludedFrames`: mostly upstrokes, so the pen body trails over the ink it just laid until the
    /// pen lifts and leaves (an "l", the right half of a "u", a rising diagonal, an "l" then a short tick).
    public static let occludedStrokes: [[Vec2]] = [
        [Vec2(0.30, 0.48), Vec2(0.30, 0.37)],
        [Vec2(0.35, 0.42), Vec2(0.35, 0.47), Vec2(0.37, 0.49), Vec2(0.40, 0.47), Vec2(0.40, 0.40)],
        [Vec2(0.45, 0.49), Vec2(0.50, 0.40)],
        [Vec2(0.55, 0.49), Vec2(0.55, 0.38)],
        [Vec2(0.58, 0.46), Vec2(0.61, 0.44)],
    ]

    /// Frames at 30 fps: `quietFrames` blank, the writing script on `desk`, `quietFrames` finished page.
    public static func frames(desk: DeskTexture, seed: UInt64, quietFrames: Int = 5) -> [ScenarioFrame] {
        let script = Scenarios.writingStrokes(strokes: strokes, fps: 30, liftHeightMM: 8, seed: seed)
        return framed(script, desk: desk, quietFrames: quietFrames)
    }

    /// Like `frames` on paper, posed like the real Desk View writing clip: a grey, opaque pen pointing toward the
    /// user (the body below the nib), the lamp casting shadows up and to the right, and `occludedStrokes`, so the pen
    /// body and its shadow sit on fresh ink for many frames after it is laid (until the pen lifts and leaves).
    public static func occludedFrames(seed: UInt64, quietFrames: Int = 5) -> [ScenarioFrame] {
        var script = Scenarios.writingStrokes(strokes: occludedStrokes, fps: 30, liftHeightMM: 8, seed: seed)
        let size = Vec2(Double(Scenarios.frameSize.width), Double(Scenarios.frameSize.height))
        for i in script.indices {
            guard var pen = script[i].spec.pen else { continue }
            // Keep the script's per-frame wobble around a near-vertical axis.
            pen.axisAngle += 1.35 - 0.95
            pen.bodyColor = (r: 150, g: 148, b: 146)
            let persp = pen.length / 90
            script[i].spec.pen = pen
            script[i].spec.hands = [
                SyntheticHand.penGripPlacement(for: pen, scale: Scenarios.handScale * persp, imageSize: size)
            ]
            script[i].spec.light = LightSpec(direction: Vec2(0.6, -0.8), shadowPixelsPerMM: 4)
        }
        return framed(script, desk: .paper, quietFrames: quietFrames)
    }

    /// Per pixel (pixel-space integer coordinates), the first frame of `frames` whose newly drawn ink passes within
    /// `radius` pixels of the pixel center; nil when no ink comes that close.
    public static func trueOnsets(_ frames: [ScenarioFrame], pixels: [(x: Int, y: Int)], radius: Double = 2.5)
        -> [Int?]
    {
        let size = Vec2(Double(Scenarios.frameSize.width), Double(Scenarios.frameSize.height))
        var out = [Int?](repeating: nil, count: pixels.count)
        var previous: [[Vec2]] = []
        for (f, frame) in frames.enumerated() {
            let ink = frame.spec.inkStrokes
            var fresh: [(Vec2, Vec2)] = []
            for (j, stroke) in ink.enumerated() {
                let old = j < previous.count ? previous[j].count : 0
                guard stroke.count > old else { continue }
                let first = max(old - 1, 0)
                for i in first..<stroke.count {
                    let a = stroke[max(i - 1, first)] * size
                    fresh.append((a, stroke[i] * size))
                }
            }
            previous = ink
            guard !fresh.isEmpty else { continue }
            for k in pixels.indices where out[k] == nil {
                let px = Double(pixels[k].x) + 0.5
                let py = Double(pixels[k].y) + 0.5
                let p = Vec2(px, py)
                if fresh.contains(where: { segmentDistance(p, $0.0, $0.1) <= radius }) { out[k] = f }
            }
        }
        return out
    }

    private static func segmentDistance(_ p: Vec2, _ a: Vec2, _ b: Vec2) -> Double {
        let ab = b - a
        let l2 = ab.lengthSquared
        guard l2 > 1e-12 else { return p.distance(to: a) }
        let t = min(max((p - a).dot(ab) / l2, 0), 1)
        return p.distance(to: a + ab * t)
    }

    /// Frames a writing script like a recording: hand-free blank lead-in, the script on `desk`, finished page.
    private static func framed(_ input: [ScenarioFrame], desk: DeskTexture, quietFrames: Int) -> [ScenarioFrame] {
        var script = input
        guard let firstFrame = script.first, let lastFrame = script.last else { return [] }
        for i in script.indices { script[i].spec.desk = desk }
        var blank = firstFrame.spec
        blank.desk = desk
        blank.pen = nil
        blank.hands = []
        blank.inkStrokes = []
        var done = lastFrame.spec
        done.desk = desk
        done.pen = nil
        done.hands = []
        func still(_ spec: SceneSpec, _ k: Int) -> ScenarioFrame {
            var s = spec
            s.seed = spec.seed &+ UInt64(5000 + k)
            s.penMotion = .zero
            return ScenarioFrame(timestamp: 0, spec: s)
        }
        var frames = (0..<quietFrames).map { still(blank, $0) } + script
        frames += (0..<quietFrames).map { still(done, 100 + $0) }
        for i in frames.indices { frames[i].timestamp = Double(i) / 30 }
        return frames
    }

    /// Labeling accuracy against the renderer's ground truth.
    public struct Score: Sendable {
        /// Frame-level pen-down precision / recall / F1.
        public var precision: Double
        public var recall: Double
        public var f1: Double
        /// Tip error (pixels) over frames that are truly touching and have a labeled tip.
        public var tipMedian: Double?
        public var tipP95: Double?
        public var tipFrames: Int
        public var intervals: Int
        /// Per kept ink-pixel onset: labeled onset frame minus the true frame its ink was drawn (pixels the true ink
        /// never comes near are skipped).
        public var onsetErrors: [Int]
        /// The labeler's output, for diagnostics.
        public var result: InkOnsetResult
        /// Per frame: ground truth touching and true tip (pixel space).
        public var truth: [Bool]
        public var trueTips: [Vec2?]
    }

    /// Renders `frames`, labels them with `parameters` and scores the labels.
    public static func score(
        _ frames: [ScenarioFrame], quietFrames: Int = 5,
        parameters: InkOnsetLabeler.Parameters = InkOnsetLabeler.Parameters()
    ) -> Score? {
        let rendered = frames.map { SceneRenderer.render($0.spec) }
        guard rendered.count > 2 * quietFrames,
            let reference = InkOnsetLabeler.median(Array(rendered.suffix(quietFrames).map(\.image)))
        else { return nil }
        let blank = InkOnsetLabeler.median(Array(rendered.prefix(quietFrames).map(\.image)))
        var labeler = InkOnsetLabeler(reference: reference, blank: blank, parameters: parameters)
        for (f, r) in zip(frames, rendered) { labeler.observe(r.image, timestamp: f.timestamp) }
        let result = labeler.finish()
        let truth = frames.map(\.penTouching)
        let size = reference.size
        let trueTips = rendered.map { $0.trueTip.map { $0 * size } }
        let c = ReplayMetrics.confusion(predicted: result.down, truth: truth)
        var errors: [Double] = []
        for i in frames.indices where truth[i] {
            guard let tip = result.tips[i], let t = trueTips[i] else { continue }
            errors.append(tip.distance(to: t))
        }
        let pixels = result.onsets.map { (x: $0.x, y: $0.y) }
        let truthOnsets = trueOnsets(frames, pixels: pixels)
        var onsetErrors: [Int] = []
        for (o, t) in zip(result.onsets, truthOnsets) {
            if let t { onsetErrors.append(o.frame - t) }
        }
        return Score(
            precision: c.precision, recall: c.recall, f1: c.f1, tipMedian: ReplayMetrics.percentile(errors, 0.5),
            tipP95: ReplayMetrics.percentile(errors, 0.95), tipFrames: errors.count,
            intervals: result.labels.intervals.count, onsetErrors: onsetErrors, result: result, truth: truth,
            trueTips: trueTips)
    }
}
