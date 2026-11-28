import DeskNotesCapture
import DeskNotesCore
import DeskNotesTestSupport
import Dispatch
import Foundation
import QuartzCore

/// Debug camera source: renders `DeskNotesTestSupport.Scenarios` (write "hi", one-finger pan, two-finger pinch,
/// looping) at 30 fps and hands the frames to the tracking pipeline exactly like `DeskCameraSession.onFrameTimed`.
/// Hand landmarks come straight from the renderer (ground truth); Vision is bypassed for synthetic frames.
final class SyntheticCameraSource: @unchecked Sendable {
    /// Pseudo device id used in the camera picker and `--synthetic`.
    static let deviceID = "desknotes.synthetic"
    /// Launch argument that selects this source at startup.
    static let launchArgument = "--synthetic"
    /// Picker entry.
    static let cameraInfo = CameraInfo(id: deviceID, name: "Synthetic (demo)", isDeskView: false)

    private static let fps = 30.0

    private let queue = DispatchQueue(label: "desknotes.synthetic", qos: .userInteractive)
    /// Timer, script position and rate statistics; touched only on `queue`.
    private var timer: DispatchSourceTimer?
    private var frames: [ScenarioFrame] = []
    private var index = 0
    private var lastTime: Double?
    private var cameraFPS = 0.0
    private let handler: @Sendable (FrameInput, Double) -> Void

    /// `handler` runs on the synthetic queue with each frame and the measured delivery rate.
    init(handler: @escaping @Sendable (FrameInput, Double) -> Void) {
        self.handler = handler
    }

    /// Starts (or restarts) the looping scenario.
    func start() {
        let script = Self.makeScript(fps: Self.fps)
        queue.sync {
            timer?.cancel()
            frames = script
            index = 0
            lastTime = nil
            cameraFPS = 0
            let timer = DispatchSource.makeTimerSource(queue: queue)
            timer.schedule(deadline: .now(), repeating: 1 / Self.fps, leeway: .milliseconds(1))
            timer.setEventHandler { [weak self] in self?.tick() }
            self.timer = timer
            timer.resume()
        }
    }

    /// Stops frame delivery.
    func stop() {
        queue.sync {
            timer?.cancel()
            timer = nil
        }
    }

    /// Runs on `queue`.
    private func tick() {
        guard timer != nil, !frames.isEmpty else { return }
        let scenario = frames[index]
        index = (index + 1) % frames.count
        let scene = SceneRenderer.render(scenario.spec)
        let now = CACurrentMediaTime()
        if let last = lastTime, now > last {
            let instant = 1 / (now - last)
            cameraFPS = cameraFPS == 0 ? instant : cameraFPS * 0.9 + 0.1 * instant
        }
        lastTime = now
        handler(FrameInput(timestamp: now, image: scene.image, hands: scene.hands), cameraFPS)
    }

    /// Writing "hi", a pan, a pinch, each separated by empty-desk frames.
    static func makeScript(fps: Double, seed: UInt64 = 7) -> [ScenarioFrame] {
        let strokes: [[Vec2]] = [
            [Vec2(0.30, 0.26), Vec2(0.30, 0.62)],
            [Vec2(0.30, 0.46), Vec2(0.35, 0.40), Vec2(0.42, 0.40), Vec2(0.47, 0.46), Vec2(0.47, 0.62)],
            [Vec2(0.60, 0.42), Vec2(0.60, 0.62)],
            [Vec2(0.60, 0.30), Vec2(0.60, 0.31)],
        ]
        let writing = Scenarios.writingStrokes(strokes: strokes, fps: fps, liftHeightMM: 8, seed: seed)
        let pan = padded(
            Scenarios.onePointerPan(from: Vec2(0.30, 0.50), to: Vec2(0.65, 0.50), frames: 45, fps: fps, seed: seed))
        let pinch = padded(
            Scenarios.twoFingerPinch(
                center: Vec2(0.5, 0.45), startSpread: 0.15, endSpread: 0.40, frames: 45, fps: fps, seed: seed))
        let gap = (0..<10).map { i in
            ScenarioFrame(
                timestamp: 0,
                spec: SceneSpec(size: Scenarios.frameSize, desk: .wood(seed: seed), hands: [], seed: seed &+ UInt64(i)))
        }
        return writing + gap + pan + gap + pinch + gap
    }

    /// Holds the first/last pose so the gesture recognizer can engage and finish.
    private static func padded(_ frames: [ScenarioFrame], lead: Int = 10, tail: Int = 16) -> [ScenarioFrame] {
        guard let first = frames.first, let last = frames.last else { return frames }
        var out: [ScenarioFrame] = []
        func hold(_ f: ScenarioFrame) {
            var copy = f
            copy.spec.seed = f.spec.seed &+ UInt64(1000 + out.count)
            out.append(copy)
        }
        for _ in 0..<lead { hold(first) }
        out += frames
        for _ in 0..<tail { hold(last) }
        return out
    }
}
