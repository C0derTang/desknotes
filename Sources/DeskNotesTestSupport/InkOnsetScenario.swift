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

    /// Frames at 30 fps: `quietFrames` blank, the writing script on `desk`, `quietFrames` finished page.
    public static func frames(desk: DeskTexture, seed: UInt64, quietFrames: Int = 5) -> [ScenarioFrame] {
        var script = Scenarios.writingStrokes(strokes: strokes, fps: 30, liftHeightMM: 8, seed: seed)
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
        return Score(
            precision: c.precision, recall: c.recall, f1: c.f1, tipMedian: ReplayMetrics.percentile(errors, 0.5),
            tipP95: ReplayMetrics.percentile(errors, 0.95), tipFrames: errors.count,
            intervals: result.labels.intervals.count, result: result, truth: truth, trueTips: trueTips)
    }
}
