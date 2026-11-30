import CoreGraphics
import DeskNotesCapture
import DeskNotesCore
import Foundation
import QuartzCore

/// What the main actor receives for each analyzed frame.
struct TrackingSnapshot: @unchecked Sendable {
    /// Engine output for this frame.
    var output: TrackingOutput
    /// Hands that went into the engine (image space), parallel to `output.roles`.
    var hands: [HandObservation]
    /// Analysis image size in pixels.
    var imageSize: Vec2
    /// Frame rate the tracking pipeline actually completes (host time between processed frames).
    var fps: Double
    /// Frame rate delivered by the camera (from presentation timestamps).
    var cameraFPS: Double
    /// Host time between frame capture and the end of engine processing, in ms (includes Vision + conversion).
    var latencyMs: Double
    /// True when the engine was reset or rebuilt before this frame; the app must drop any tracker-owned stroke.
    var engineWasReset: Bool
    /// Engine stroke ordinal of each `.began` in `output.ink`, in order (the key of `CapturedInkUpdate.strokeCredits`).
    var strokeOrdinals: [Int]
    /// Ink-capture session: changes whenever the engine (and so its capture raster) was reset or rebuilt.
    var captureSession: Int
    /// Capture generation this frame belongs to; snapshots from an older generation (before a stop / start /
    /// reset) must be ignored.
    var generation: Int
    /// True on throttled (~15 fps) frames meant for display; only these carry images.
    var isDisplayFrame: Bool
    /// Preview image (display frames only, when the preview is enabled).
    var previewImage: CGImage?
    /// Analysis frame for color picking / paper detection (display frames only).
    var frameImage: BGRAImage?
}

/// Owns the Desk View capture session and the `TrackingEngine`. The engine lives on the capture queue (it is only
/// touched inside `onFrame`); the main actor talks to it through lock-protected pending changes that are applied at
/// the start of the next frame, and receives a `TrackingSnapshot` per frame via `DispatchQueue.main`.
final class TrackingController: @unchecked Sendable {
    /// Preview / overlay refresh rate.
    static let displayRate = 15.0

    private let session = DeskCameraSession()
    private var synthetic: SyntheticCameraSource?
    /// Serial queue every engine mutation and `process` call runs on, whichever source delivered the frame.
    private let processQueue = DispatchQueue(label: "desknotes.tracking", qos: .userInteractive)
    private let lock = NSLock()

    // Guarded by `lock`.
    private var pendingSettings: TrackingSettings?
    private var pendingMapping: (any DeskMapping)?
    private var pendingReset = false
    private var externalPenDown = false
    private var previewEnabled = true
    private var recorder: RecordingSink?
    private var deliver: (@MainActor (TrackingSnapshot) -> Void)?
    private var generation = 0
    /// False between `stop()` and the end of the next `start()`: frames still in flight are dropped.
    private var accepting = false
    /// Source of the running capture; frames from any other source (late frames after a switch) are dropped.
    private var activeSource = FrameSource.camera
    /// Frames queued on `processQueue` and not yet processed.
    private var queuedFrames = 0
    private static let maxQueuedFrames = 2

    private enum FrameSource { case camera, synthetic }

    // Capture queue only.
    private var engine: TrackingEngine
    private var settings: TrackingSettings
    private var lastDisplayTime = -Double.infinity
    private var lastFrameTime: Double?
    private var fps = 0.0
    /// Ordinal the current engine gives its next stroke (it numbers strokes over its lifetime; `reset()` keeps going).
    private var nextStrokeOrdinal = 0
    private var captureSession = 0

    init(settings: TrackingSettings, mapping: any DeskMapping, frameRate: FrameRatePolicy = .locked30) {
        self.settings = settings
        session.setFrameRate(frameRate)
        engine = StageFactory.makeEngine(settings: settings, mapping: mapping)
        session.onFrameWithSource = { [weak self] frame, source, timing in
            self?.enqueue(frame, fullResolution: source, cameraFPS: timing.cameraFPS, source: .camera)
        }
        synthetic = SyntheticCameraSource { [weak self] frame, fps in
            self?.enqueue(frame, cameraFPS: fps, source: .synthetic)
        }
    }

    /// Changes the camera frame-rate policy; applied live by the capture session.
    func setFrameRate(_ policy: FrameRatePolicy) { session.setFrameRate(policy) }

    /// Sets the main-actor receiver of per-frame snapshots.
    func setReceiver(_ receiver: @escaping @MainActor (TrackingSnapshot) -> Void) {
        lock.withLock { deliver = receiver }
    }

    /// The current capture generation (bumped by `start`, `stop` and `requestReset`).
    var currentGeneration: Int { lock.withLock { generation } }

    /// Starts capture off the main thread (`DeskCameraSession.start` blocks while configuring). Bumps the generation
    /// synchronously, before the first suspension.
    func start(cameraID: String?) async throws {
        let startGeneration = lock.withLock { () -> Int in
            generation += 1
            pendingReset = true
            activeSource = cameraID == SyntheticCameraSource.deviceID ? .synthetic : .camera
            return generation
        }
        if cameraID == SyntheticCameraSource.deviceID {
            session.stop()
            synthetic?.start()
            lock.withLock { if generation == startGeneration { accepting = true } }
            return
        }
        synthetic?.stop()
        let session = self.session
        try await Task.detached(priority: .userInitiated) { try session.start(cameraID: cameraID) }.value
        // Only accept frames if no stop / start happened meanwhile.
        lock.withLock { if generation == startGeneration { accepting = true } }
    }

    /// Stops capture and drops frames until the next `start`; the engine is reset on the first frame after it.
    func stop() {
        lock.withLock {
            generation += 1
            accepting = false
            pendingReset = true
        }
        synthetic?.stop()
        session.stop()
    }

    /// Applies new settings on the next frame (rebuilding the stages if they changed).
    func update(settings: TrackingSettings) { lock.withLock { pendingSettings = settings } }

    /// Applies a new desk mapping on the next frame (and resets the engine so no stroke jumps).
    func update(mapping: any DeskMapping) { lock.withLock { pendingMapping = mapping } }

    /// Resets the engine on the next frame.
    func requestReset() {
        lock.withLock {
            generation += 1
            pendingReset = true
        }
    }

    /// Pen-down signal for `PenDownMode.external`.
    func setExternalPenDown(_ down: Bool) { lock.withLock { externalPenDown = down } }

    /// Whether display frames should carry a preview `CGImage`.
    func setPreviewEnabled(_ enabled: Bool) { lock.withLock { previewEnabled = enabled } }

    /// Starts appending every analyzed frame to `sink`.
    func startRecording(_ sink: RecordingSink) {
        // The native-size copy is made on the capture queue (before the camera buffer is recycled), only while needed.
        session.copiesSourceFrames = sink.recordsFullResolution
        lock.withLock { recorder = sink }
    }

    /// Stops recording; `completion` runs on the main queue after the files are flushed.
    func stopRecording(completion: @escaping @MainActor (RecordingSink.Summary) -> Void) {
        let sink = lock.withLock { () -> RecordingSink? in
            defer { recorder = nil }
            return recorder
        }
        session.copiesSourceFrames = false
        sink?.finish(completion: completion)
    }

    /// Stops recording and blocks until the files are flushed (app termination). Returns the summary, if recording.
    @discardableResult
    func stopRecordingSynchronously() -> RecordingSink.Summary? {
        let sink = lock.withLock { () -> RecordingSink? in
            defer { recorder = nil }
            return recorder
        }
        session.copiesSourceFrames = false
        return sink?.finishSynchronously()
    }

    // MARK: Capture queue

    /// Tags the frame with the generation at delivery and hops onto `processQueue`; drops it when the source is not
    /// the active one or the processing queue is already behind.
    private func enqueue(
        _ frame: FrameInput, fullResolution: BGRAImage? = nil, cameraFPS: Double, source: FrameSource
    ) {
        let deliveredGeneration = lock.withLock { () -> Int? in
            guard accepting, source == activeSource, queuedFrames < Self.maxQueuedFrames else { return nil }
            queuedFrames += 1
            return generation
        }
        guard let deliveredGeneration else { return }
        processQueue.async { [self] in
            lock.withLock { queuedFrames -= 1 }
            process(
                frame, fullResolution: fullResolution, isCamera: source == .camera, cameraFPS: cameraFPS,
                deliveredGeneration: deliveredGeneration)
        }
    }

    private func process(
        _ frame: FrameInput, fullResolution: BGRAImage?, isCamera: Bool, cameraFPS: Double, deliveredGeneration: Int
    ) {
        let state = lock.withLock { () -> (FrameState)? in
            guard accepting, generation == deliveredGeneration else { return nil }
            defer {
                pendingSettings = nil
                pendingMapping = nil
                pendingReset = false
            }
            return FrameState(
                settings: pendingSettings, mapping: pendingMapping, reset: pendingReset, penDown: externalPenDown,
                preview: previewEnabled, sink: recorder, receiver: deliver, generation: generation)
        }
        guard let state else { return }
        let (newSettings, newMapping, reset, penDown, preview, sink, receiver) = (
            state.settings, state.mapping, state.reset, state.penDown, state.preview, state.sink, state.receiver
        )

        var engineWasReset = false
        if let newSettings {
            if newSettings.stagesDiffer(from: settings) {
                engine = StageFactory.makeEngine(settings: newSettings, mapping: engine.mapping)
                engineWasReset = true
                nextStrokeOrdinal = 0
            } else {
                engine.configuration.penDownMode = newSettings.penDownMode
            }
            settings = newSettings
        }
        if let newMapping {
            // Rebuilt (a fresh engine is a reset) so the pen stages' direction prior follows the new calibration.
            engine = StageFactory.makeEngine(settings: settings, mapping: newMapping)
            engineWasReset = true
            nextStrokeOrdinal = 0
        }
        if reset {
            engine.reset()
            engineWasReset = true
        }
        engine.externalPenDown = penDown

        sink?.append(frame, fullResolution: fullResolution, isCamera: isCamera)
        let output = engine.process(frame)
        if engineWasReset { captureSession += 1 }
        var strokeOrdinals: [Int] = []
        for event in output.ink {
            guard case .began = event else { continue }
            strokeOrdinals.append(nextStrokeOrdinal)
            nextStrokeOrdinal += 1
        }

        let now = CACurrentMediaTime()
        if let last = lastFrameTime, now > last {
            fps = FrameRatePolicy.rolling(previous: fps, instant: 1 / (now - last))
        }
        lastFrameTime = now

        let isDisplay =
            frame.timestamp - lastDisplayTime >= 1 / Self.displayRate - 0.005 || frame.timestamp < lastDisplayTime
        if isDisplay { lastDisplayTime = frame.timestamp }
        let snapshot = TrackingSnapshot(
            output: output, hands: frame.hands, imageSize: frame.image.size, fps: fps, cameraFPS: cameraFPS,
            latencyMs: (CACurrentMediaTime() - frame.timestamp) * 1000, engineWasReset: engineWasReset,
            strokeOrdinals: strokeOrdinals, captureSession: captureSession, generation: state.generation,
            isDisplayFrame: isDisplay,
            previewImage: isDisplay && preview ? PixelBufferConversion.cgImage(from: frame.image) : nil,
            frameImage: isDisplay ? frame.image : nil)
        guard let receiver else { return }
        DispatchQueue.main.async { MainActor.assumeIsolated { receiver(snapshot) } }
    }

    /// Lock-protected values read once at the start of each frame.
    private struct FrameState {
        var settings: TrackingSettings?
        var mapping: (any DeskMapping)?
        var reset: Bool
        var penDown: Bool
        var preview: Bool
        var sink: RecordingSink?
        var receiver: (@MainActor (TrackingSnapshot) -> Void)?
        var generation: Int
    }
}

/// Writes analyzed frames with `FrameRecorder` on its own serial queue so JPEG encoding never stalls capture.
/// With `recordsFullResolution` the stored frames are the camera's native size (analysis still runs on the copy).
final class RecordingSink: @unchecked Sendable {
    /// Result of a finished recording.
    struct Summary: Sendable {
        var directory: URL
        var written: Int
        /// Frames the recorder rejected (backlog, encode failure, or no native copy in a full-resolution recording).
        var dropped: Int
        /// Frames missing between the written frames' timestamps (dropped ones, frames rejected before the recorder,
        /// frames the camera discarded).
        var missing: Int
    }

    /// Frames waiting to be encoded before new frames are dropped.
    static let maxPending = 8

    let directory: URL
    private let recorder: FrameRecorder
    /// Whether the session should hand over native-size frames for this recording.
    let recordsFullResolution: Bool
    private let queue = DispatchQueue(label: "desknotes.recording", qos: .utility)
    private let lock = NSLock()
    private var pending = 0
    private var written = 0
    private var dropped = 0
    private var timestamps: [TimeInterval] = []
    private var finished = false
    /// Recording queue only.
    private var closed = false

    /// Creates the recording directory and its files.
    init(directory: URL, fullResolution: Bool = false) throws {
        self.directory = directory
        recordsFullResolution = fullResolution
        recorder = try FrameRecorder(directory: directory, fullResolution: fullResolution)
    }

    /// Recording root: `~/Library/Application Support/DeskNotes/Recordings`.
    static func recordingsRoot() throws -> URL {
        let support = try FileManager.default.url(
            for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
        return support.appendingPathComponent("DeskNotes/Recordings", isDirectory: true)
    }

    /// A new timestamped recording directory URL (not yet created).
    static func newRecordingDirectory(now: Date = Date()) throws -> URL {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd_HH-mm-ss"
        return try recordingsRoot().appendingPathComponent(f.string(from: now), isDirectory: true)
    }

    /// Queues one frame (called on the capture queue); drops it if the encoder is too far behind.
    /// Enqueuing happens under the same lock as the `finished` check, so no frame is queued after `finish`.
    func append(_ frame: FrameInput, fullResolution: BGRAImage? = nil, isCamera: Bool = true) {
        lock.withLock {
            guard !finished else { return }
            guard pending < Self.maxPending else {
                dropped += 1
                return
            }
            pending += 1
            queue.async { [self] in
                let result = try? recorder.append(frame, fullResolution: fullResolution, cameraSource: isCamera)
                lock.withLock {
                    pending -= 1
                    switch result {
                    case .written:
                        written += 1
                        timestamps.append(frame.timestamp)
                    case .skippedAwaitingFirstNativeFrame: break
                    case .dropped, nil: dropped += 1
                    }
                }
            }
        }
    }

    /// Flushes and closes the files after queued frames are written, then reports on the main queue.
    func finish(completion: @escaping @MainActor (Summary) -> Void) {
        guard markFinished() else { return }
        queue.async { [self] in
            let summary = close()
            DispatchQueue.main.async { MainActor.assumeIsolated { completion(summary) } }
        }
    }

    /// Like `finish(completion:)` but blocks until the files are flushed.
    func finishSynchronously() -> Summary {
        _ = markFinished()
        return queue.sync { close() }
    }

    /// Sets `finished`; false if it was already set.
    private func markFinished() -> Bool {
        lock.withLock {
            defer { finished = true }
            return !finished
        }
    }

    /// Runs on `queue`.
    private func close() -> Summary {
        if !closed {
            try? recorder.finish()
            closed = true
        }
        return lock.withLock {
            Summary(
                directory: directory, written: written, dropped: dropped,
                missing: RecordingGaps.missingFrames(timestamps: timestamps))
        }
    }
}
