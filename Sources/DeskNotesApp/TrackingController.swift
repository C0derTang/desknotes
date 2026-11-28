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
    /// Capture rate estimated from frame timestamps.
    var fps: Double
    /// Host time between frame capture and the end of engine processing, in ms (includes Vision + conversion).
    var latencyMs: Double
    /// True when the engine was reset or rebuilt before this frame; the app must drop any tracker-owned stroke.
    var engineWasReset: Bool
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
    private let lock = NSLock()

    // Guarded by `lock`.
    private var pendingSettings: TrackingSettings?
    private var pendingMapping: (any DeskMapping)?
    private var pendingReset = false
    private var externalPenDown = false
    private var previewEnabled = true
    private var recorder: RecordingSink?
    private var deliver: (@MainActor (TrackingSnapshot) -> Void)?

    // Capture queue only.
    private var engine: TrackingEngine
    private var settings: TrackingSettings
    private var lastDisplayTime = -Double.infinity
    private var lastFrameTime: Double?
    private var fps = 0.0

    init(settings: TrackingSettings, mapping: any DeskMapping) {
        self.settings = settings
        engine = StageFactory.makeEngine(settings: settings, mapping: mapping)
        session.onFrame = { [weak self] frame in self?.process(frame) }
    }

    /// Sets the main-actor receiver of per-frame snapshots.
    func setReceiver(_ receiver: @escaping @MainActor (TrackingSnapshot) -> Void) {
        lock.withLock { deliver = receiver }
    }

    /// Starts capture off the main thread (`DeskCameraSession.start` blocks while configuring).
    func start(cameraID: String?) async throws {
        lock.withLock { pendingReset = true }
        let session = self.session
        try await Task.detached(priority: .userInitiated) { try session.start(cameraID: cameraID) }.value
    }

    /// Stops capture; the engine is reset on the first frame after the next start.
    func stop() {
        lock.withLock { pendingReset = true }
        session.stop()
    }

    /// Applies new settings on the next frame (rebuilding the stages if they changed).
    func update(settings: TrackingSettings) { lock.withLock { pendingSettings = settings } }

    /// Applies a new desk mapping on the next frame (and resets the engine so no stroke jumps).
    func update(mapping: any DeskMapping) { lock.withLock { pendingMapping = mapping } }

    /// Resets the engine on the next frame.
    func requestReset() { lock.withLock { pendingReset = true } }

    /// Pen-down signal for `PenDownMode.external`.
    func setExternalPenDown(_ down: Bool) { lock.withLock { externalPenDown = down } }

    /// Whether display frames should carry a preview `CGImage`.
    func setPreviewEnabled(_ enabled: Bool) { lock.withLock { previewEnabled = enabled } }

    /// Starts appending every analyzed frame to `sink`.
    func startRecording(_ sink: RecordingSink) { lock.withLock { recorder = sink } }

    /// Stops recording; `completion` runs on the main queue after the files are flushed.
    func stopRecording(completion: @escaping @MainActor (RecordingSink.Summary) -> Void) {
        let sink = lock.withLock { () -> RecordingSink? in
            defer { recorder = nil }
            return recorder
        }
        sink?.finish(completion: completion)
    }

    // MARK: Capture queue

    private func process(_ frame: FrameInput) {
        let (newSettings, newMapping, reset, penDown, preview, sink, receiver) = lock.withLock {
            defer {
                pendingSettings = nil
                pendingMapping = nil
                pendingReset = false
            }
            return (pendingSettings, pendingMapping, pendingReset, externalPenDown, previewEnabled, recorder, deliver)
        }

        var engineWasReset = false
        if let newSettings {
            if newSettings.stagesDiffer(from: settings) {
                engine = StageFactory.makeEngine(settings: newSettings, mapping: engine.mapping)
                engineWasReset = true
            } else {
                engine.configuration.penDownMode = newSettings.penDownMode
            }
            settings = newSettings
        }
        if let newMapping {
            engine.mapping = newMapping
            engine.reset()
            engineWasReset = true
        }
        if reset {
            engine.reset()
            engineWasReset = true
        }
        engine.externalPenDown = penDown

        sink?.append(frame)
        let output = engine.process(frame)

        if let last = lastFrameTime, frame.timestamp > last {
            let instant = 1 / (frame.timestamp - last)
            fps = fps == 0 ? instant : fps * 0.9 + instant * 0.1
        }
        lastFrameTime = frame.timestamp

        let isDisplay =
            frame.timestamp - lastDisplayTime >= 1 / Self.displayRate - 0.005 || frame.timestamp < lastDisplayTime
        if isDisplay { lastDisplayTime = frame.timestamp }
        let snapshot = TrackingSnapshot(
            output: output, hands: frame.hands, imageSize: frame.image.size, fps: fps,
            latencyMs: (CACurrentMediaTime() - frame.timestamp) * 1000, engineWasReset: engineWasReset,
            isDisplayFrame: isDisplay,
            previewImage: isDisplay && preview ? PixelBufferConversion.cgImage(from: frame.image) : nil,
            frameImage: isDisplay ? frame.image : nil)
        guard let receiver else { return }
        DispatchQueue.main.async { MainActor.assumeIsolated { receiver(snapshot) } }
    }
}

/// Writes analyzed frames with `FrameRecorder` on its own serial queue so JPEG encoding never stalls capture.
final class RecordingSink: @unchecked Sendable {
    /// Result of a finished recording.
    struct Summary: Sendable {
        var directory: URL
        var written: Int
        var dropped: Int
    }

    /// Frames waiting to be encoded before new frames are dropped.
    static let maxPending = 8

    let directory: URL
    private let recorder: FrameRecorder
    private let queue = DispatchQueue(label: "desknotes.recording", qos: .utility)
    private let lock = NSLock()
    private var pending = 0
    private var written = 0
    private var dropped = 0
    private var finished = false

    /// Creates the recording directory and its files.
    init(directory: URL) throws {
        self.directory = directory
        recorder = try FrameRecorder(directory: directory)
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
    func append(_ frame: FrameInput) {
        let accept = lock.withLock { () -> Bool in
            guard !finished else { return false }
            guard pending < Self.maxPending else {
                dropped += 1
                return false
            }
            pending += 1
            return true
        }
        guard accept else { return }
        queue.async { [self] in
            let ok = (try? recorder.append(frame)) != nil
            lock.withLock {
                pending -= 1
                if ok { written += 1 } else { dropped += 1 }
            }
        }
    }

    /// Flushes and closes the files after queued frames are written, then reports on the main queue.
    func finish(completion: @escaping @MainActor (Summary) -> Void) {
        lock.withLock { finished = true }
        queue.async { [self] in
            try? recorder.finish()
            let summary = lock.withLock { Summary(directory: directory, written: written, dropped: dropped) }
            DispatchQueue.main.async { MainActor.assumeIsolated { completion(summary) } }
        }
    }
}
