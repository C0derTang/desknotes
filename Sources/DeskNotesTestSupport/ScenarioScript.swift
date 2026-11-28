import DeskNotesCore
import Foundation

/// One frame of a scripted scenario with its ground truth.
public struct ScenarioFrame: Sendable {
    /// Seconds since the scenario start, strictly increasing.
    public var timestamp: TimeInterval
    public var spec: SceneSpec
    /// Ground truth: the pen tip is on the desk this frame.
    public var penTouching: Bool
    /// Index of the stroke being drawn while touching, nil while hovering or lifted.
    public var strokeIndex: Int?

    /// Creates a scenario frame.
    public init(timestamp: TimeInterval, spec: SceneSpec, penTouching: Bool = false, strokeIndex: Int? = nil) {
        self.timestamp = timestamp
        self.spec = spec
        self.penTouching = penTouching
        self.strokeIndex = strokeIndex
    }
}

/// Scripted multi-frame scenarios (960×720, wood desk, default light) with ground truth per frame.
public enum Scenarios {
    /// Frame size used by every scenario.
    public static let frameSize = (width: 960, height: 720)
    /// Hand length in pixels at desk level.
    public static let handScale = 340.0
    /// Pen tip speed while writing, pixels per second.
    public static let writingSpeed = 220.0
    /// Pen speed while travelling between strokes, pixels per second.
    public static let travelSpeed = 450.0
    /// Distance from the camera to the desk in mm (drives apparent hand/pen scale with height).
    public static let cameraHeightMM = 350.0
    /// Camera exposure time in seconds; the pen is motion-blurred over the distance it moves during it
    /// (dim desk light keeps exposures long: ~3.7 px smear at writing speed and 30 fps).
    public static let exposureTime = 1.0 / 60

    /// Writes `strokes` (image space) with the pen touching, lifting to `liftHeightMM` between strokes.
    /// Sequence: hover → descend → stroke → lift → travel → descend → … → lift → hover. Ink accumulates behind
    /// the tip. The pen-grip hand follows the pen and grows slightly with height (perspective), and the pen is
    /// motion-blurred over `exposureTime`. `liftHeightMM` is clamped to at least 0.5 mm so lifted frames always
    /// have a real gap. `strokeIndex` is the index into `strokes` as given (empty strokes are skipped but keep
    /// their slot).
    public static func writingStrokes(strokes: [[Vec2]], fps: Double, liftHeightMM: Double, seed: UInt64)
        -> [ScenarioFrame]
    {
        let size = Vec2(Double(frameSize.width), Double(frameSize.height))
        let paths = strokes.enumerated().compactMap { k, stroke in
            stroke.isEmpty ? nil : (index: k, points: stroke.map { $0 * size })
        }
        guard let firstPoint = paths.first?.points.first, fps > 0 else { return [] }
        let lift = max(liftHeightMM, 0.5)
        let transition = max(2, Int((0.2 * fps).rounded()))
        var rng = SeededRandom(seed: seed ^ 0x5EED_F00D)
        var frames: [ScenarioFrame] = []
        var finished: [[Vec2]] = []
        var previousTip: Vec2?
        let exposureFraction = min(max(exposureTime * fps, 0), 1)

        func emit(_ tipPx: Vec2, height: Double, current: [Vec2]?, stroke: Int?) {
            let wobble = 0.012 * rng.nextGaussian()
            let persp = cameraHeightMM / (cameraHeightMM - min(height, cameraHeightMM * 0.5))
            let pen = PenSpec(
                tip: tipPx / size, height: height, axisAngle: 0.95 + wobble, length: 90 * persp,
                bodyWidth: 16 * persp)
            let hand = SyntheticHand.penGripPlacement(for: pen, scale: handScale * persp, imageSize: size)
            var ink = finished.map { $0.map { $0 / size } }
            if let current, !current.isEmpty { ink.append(current.map { $0 / size }) }
            let motion = previousTip.map { (tipPx - $0) * exposureFraction } ?? .zero
            previousTip = tipPx
            let spec = SceneSpec(
                size: frameSize, desk: .wood(seed: seed), pen: pen, hands: [hand], inkStrokes: ink,
                seed: seed &+ UInt64(frames.count), penMotion: motion)
            frames.append(
                ScenarioFrame(
                    timestamp: Double(frames.count) / fps, spec: spec, penTouching: height <= 0, strokeIndex: stroke))
        }

        for _ in 0..<transition { emit(firstPoint, height: lift, current: nil, stroke: nil) }
        for (order, (k, path)) in paths.enumerated() {
            // Descend: heights stay strictly above zero until the first drawing frame.
            for i in 0..<transition {
                let t = Double(i + 1) / Double(transition + 1)
                emit(path[0], height: lift * (0.5 + 0.5 * cos(Double.pi * t)), current: nil, stroke: nil)
            }
            let samples = resample(path, step: writingSpeed / fps)
            for i in samples.indices {
                emit(samples[i], height: 0, current: Array(samples[...i]), stroke: k)
            }
            finished.append(samples)
            let end = samples[samples.count - 1]
            for i in 0..<transition {
                let t = Double(i + 1) / Double(transition)
                emit(end, height: lift * (0.5 - 0.5 * cos(Double.pi * t)), current: nil, stroke: nil)
            }
            if order + 1 < paths.count {
                let next = paths[order + 1].points[0]
                let n = max(1, Int((end.distance(to: next) / (travelSpeed / fps)).rounded(.up)))
                for i in 1...n {
                    emit(Vec2.lerp(end, next, Double(i) / Double(n)), height: lift, current: nil, stroke: nil)
                }
            }
        }
        let last = finished.last!.last!
        for _ in 0..<transition { emit(last, height: lift, current: nil, stroke: nil) }
        return frames
    }

    /// One pointing hand whose index fingertip glides (ease in/out) from `from` to `to` (image space).
    public static func onePointerPan(from: Vec2, to: Vec2, frames: Int, fps: Double, seed: UInt64) -> [ScenarioFrame] {
        let size = Vec2(Double(frameSize.width), Double(frameSize.height))
        return (0..<max(frames, 0)).map { i in
            let t = ease(frames > 1 ? Double(i) / Double(frames - 1) : 0)
            let hand = SyntheticHand.placement(
                pose: .point, joint: .indexTip, at: Vec2.lerp(from, to, t), rotation: -0.1, scale: handScale,
                imageSize: size)
            let spec = SceneSpec(
                size: frameSize, desk: .wood(seed: seed), hands: [hand], seed: seed &+ UInt64(i), handHeightMM: 12)
            return ScenarioFrame(timestamp: Double(i) / fps, spec: spec)
        }
    }

    /// A two-finger hand whose index/middle tip midpoint stays at `center` (image space) while the tip spread
    /// (in hand lengths) eases from `startSpread` to `endSpread`.
    public static func twoFingerPinch(
        center: Vec2, startSpread: Double, endSpread: Double, frames: Int, fps: Double, seed: UInt64
    ) -> [ScenarioFrame] {
        let size = Vec2(Double(frameSize.width), Double(frameSize.height))
        return (0..<max(frames, 0)).map { i in
            let t = ease(frames > 1 ? Double(i) / Double(frames - 1) : 0)
            let spread = startSpread + (endSpread - startSpread) * t
            let hand = SyntheticHand.twoFingerPlacement(
                spread: spread, center: center, rotation: 0, scale: handScale, imageSize: size)
            let spec = SceneSpec(
                size: frameSize, desk: .wood(seed: seed), hands: [hand], seed: seed &+ UInt64(i), handHeightMM: 12)
            return ScenarioFrame(timestamp: Double(i) / fps, spec: spec)
        }
    }

    private static func ease(_ t: Double) -> Double { t * t * (3 - 2 * t) }

    /// Points along `path` every `step` pixels, always including both endpoints.
    static func resample(_ path: [Vec2], step: Double) -> [Vec2] {
        guard path.count > 1, step > 0 else { return path }
        var out = [path[0]]
        var carry = 0.0
        for i in 1..<path.count {
            let a = path[i - 1]
            let b = path[i]
            let segment = a.distance(to: b)
            guard segment > 0 else { continue }
            var d = step - carry
            while d <= segment {
                out.append(Vec2.lerp(a, b, d / segment))
                d += step
            }
            carry = segment - (d - step)
        }
        if out[out.count - 1].distance(to: path[path.count - 1]) > 1e-9 { out.append(path[path.count - 1]) }
        return out
    }
}
