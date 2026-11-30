import AVFoundation
import DeskNotesCore

public enum DeskCameraError: Error {
    case noCamera
    case cannotAddInput
    case cannotAddOutput
}

/// How the capture device's frame rate is chosen.
public enum FrameRatePolicy: String, Sendable, CaseIterable {
    /// Min and max frame duration pinned to 1/30 s (clamped to what the format supports): sharper, less motion blur,
    /// darker in dim rooms.
    case locked30
    /// The camera decides; in low light auto-exposure may drop to 15 fps (brighter image).
    case auto

    /// Frame rate the device must be pinned to, or nil to leave it to the camera. `supported` are the active
    /// format's `videoSupportedFrameRateRanges`; a 30 fps request outside them is clamped to the nearest bound.
    public static func targetFPS(for policy: FrameRatePolicy, supported: [ClosedRange<Double>]) -> Double? {
        guard policy == .locked30, !supported.isEmpty else { return nil }
        let want = 30.0
        if supported.contains(where: { $0.contains(want) }) { return want }
        var best = want
        var bestDistance = Double.infinity
        for range in supported {
            let clamped = min(max(want, range.lowerBound), range.upperBound)
            if abs(clamped - want) < bestDistance {
                bestDistance = abs(clamped - want)
                best = clamped
            }
        }
        return best
    }

    /// Whether the device's current min/max frame durations (seconds) differ from what `target` requires.
    /// Always false for nil (auto): there is nothing to enforce.
    public static func needsReapply(targetFPS: Double?, minDuration: Double, maxDuration: Double) -> Bool {
        guard let targetFPS, targetFPS > 0 else { return false }
        let wanted = 1 / targetFPS
        let tolerance = 0.0005
        return abs(minDuration - wanted) > tolerance || abs(maxDuration - wanted) > tolerance
    }

    /// Exponential rolling average of an instantaneous rate; the first sample (previous 0) seeds it.
    public static func rolling(previous: Double, instant: Double) -> Double {
        previous == 0 ? instant : previous * 0.9 + instant * 0.1
    }
}

/// Latency split for one delivered frame, in seconds.
public struct CaptureTiming: Sendable, Equatable {
    /// Presentation timestamp → delivery to the app (`captureOutput` entry): sensor, ISP and driver latency.
    public var cameraDelay: TimeInterval
    /// Delivery → `onFrame` callback: scaling, readback and hand-pose cost on the capture queue.
    public var processing: TimeInterval
    /// Rolling frame rate delivered by the camera (from presentation timestamps); 0 until two frames have arrived.
    public var cameraFPS: Double

    public init(cameraDelay: TimeInterval, processing: TimeInterval, cameraFPS: Double = 0) {
        self.cameraDelay = cameraDelay
        self.processing = processing
        self.cameraFPS = cameraFPS
    }

    /// `cameraDelay + processing`.
    public var total: TimeInterval { cameraDelay + processing }
}

/// Captures Desk View frames, runs hand-pose detection, and delivers `FrameInput`s on a private serial queue.
public final class DeskCameraSession: NSObject, @unchecked Sendable, AVCaptureVideoDataOutputSampleBufferDelegate {
    public struct Configuration: Sendable {
        public var analysisWidth: Int = 960
        public var detectHands: Bool = true
        public var maxHands: Int = 2
        /// Ask the capture output to scale to `analysisWidth` in hardware (preview frames are then that size too).
        /// Off by default (the analysis copy is made with vImage either way).
        public var hardwareScaling: Bool = false
        /// How hand-pose detection pads and orients the analysis image (Vision runs on that copy, not the buffer).
        public var handPose: VisionInputPreparation = .init()
        /// Initial frame-rate policy; change it while running with `setFrameRate(_:)`.
        public var frameRate: FrameRatePolicy = .locked30
        public init() {}
    }

    private let configuration: Configuration
    private let session = AVCaptureSession()
    private let queue = DispatchQueue(label: "desknotes.capture", qos: .userInteractive)
    private let sessionQueue = DispatchQueue(label: "desknotes.capture.session", qos: .userInitiated)
    private let detector: HandPoseDetector
    private let lock = NSLock()
    private var wantsRunning = false
    private var frameHandler: (@Sendable (FrameInput) -> Void)?
    private var timedHandler: (@Sendable (FrameInput, CaptureTiming) -> Void)?
    private var sourceHandler: (@Sendable (FrameInput, BGRAImage?, CaptureTiming) -> Void)?
    private var copiesSourceFrames_ = false
    private var previewHandler: (@Sendable (CVPixelBuffer, TimeInterval) -> Void)?
    private var activeCameraID: String?
    private var input: AVCaptureDeviceInput?
    private var output: AVCaptureVideoDataOutput?
    private var frameRatePolicy: FrameRatePolicy
    private var activeDevice: AVCaptureDevice?
    /// Capture queue only.
    /// Set (under `lock`) on stop / camera change; the capture queue then restarts its fps statistics.
    private var rateStatsStale = false
    private var lastPTS: Double?
    private var cameraFPS = 0.0
    private var framesSinceRateCheck = 0
    /// Frames between checks that the device still holds the locked frame duration.
    static let rateCheckInterval = 60

    /// Called on the capture queue for every analyzed frame. Must be cheap or hop queues.
    public var onFrame: (@Sendable (FrameInput) -> Void)? {
        get { lock.withLock { frameHandler } }
        set { lock.withLock { frameHandler = newValue } }
    }

    /// Like `onFrame`, but also receives the camera-delay / processing latency split. Both may be set.
    public var onFrameTimed: (@Sendable (FrameInput, CaptureTiming) -> Void)? {
        get { lock.withLock { timedHandler } }
        set { lock.withLock { timedHandler = newValue } }
    }

    /// Like `onFrameTimed`, plus a copy of the camera frame at its native size (nil unless `copiesSourceFrames` is
    /// set). The copy is made before the camera buffer is recycled. Does not change the analysis image.
    public var onFrameWithSource: (@Sendable (FrameInput, BGRAImage?, CaptureTiming) -> Void)? {
        get { lock.withLock { sourceHandler } }
        set { lock.withLock { sourceHandler = newValue } }
    }

    /// Whether `onFrameWithSource` receives a native-size copy of each camera frame (costs one memcpy per frame on
    /// the capture queue, so turn it on only while recording full-resolution frames).
    public var copiesSourceFrames: Bool {
        get { lock.withLock { copiesSourceFrames_ } }
        set { lock.withLock { copiesSourceFrames_ = newValue } }
    }

    /// Called on the capture queue with the camera pixel buffer, no extra work (full-res unless `hardwareScaling`).
    public var onPreviewFrame: (@Sendable (CVPixelBuffer, TimeInterval) -> Void)? {
        get { lock.withLock { previewHandler } }
        set { lock.withLock { previewHandler = newValue } }
    }

    public init(configuration: Configuration = .init()) {
        self.configuration = configuration
        frameRatePolicy = configuration.frameRate
        detector = HandPoseDetector(maxHands: configuration.maxHands, preparation: configuration.handPose)
        super.init()
    }

    /// Whether capture has been started and not stopped.
    public var isRunning: Bool { lock.withLock { wantsRunning } }

    /// What `start(cameraID:)` must do given the current state.
    public enum StartAction: Sendable, Equatable {
        /// Already running on the requested camera.
        case none
        /// Not running: configure and start.
        case start
        /// Running on a different camera: stop, reconfigure, start.
        case reconfigure
    }

    /// Pure decision logic for `start(cameraID:)`; `requestedID` is the resolved device ID.
    public static func startAction(running: Bool, activeCameraID: String?, requestedID: String) -> StartAction {
        guard running else { return .start }
        return activeCameraID == requestedID ? .none : .reconfigure
    }

    /// Starts capture. `cameraID` nil = first Desk View camera (falls back to the first video device).
    /// Calling it while running on a different camera switches cameras; the same camera is a no-op.
    public func start(cameraID: String?) throws {
        try sessionQueue.sync {
            let device: AVCaptureDevice
            if let cameraID {
                guard let d = AVCaptureDevice(uniqueID: cameraID) else { throw DeskCameraError.noCamera }
                device = d
            } else {
                guard let id = CameraDiscovery.availableCameras().first?.id, let d = AVCaptureDevice(uniqueID: id)
                else { throw DeskCameraError.noCamera }
                device = d
            }
            let action = Self.startAction(
                running: lock.withLock { wantsRunning }, activeCameraID: activeCameraID, requestedID: device.uniqueID)
            if action == .none { return }
            if action == .reconfigure {
                session.stopRunning()
                lock.withLock {
                    activeDevice = nil
                    rateStatsStale = true
                }
            }
            session.beginConfiguration()
            do {
                try configureSession(with: device)
            } catch {
                session.commitConfiguration()
                if action == .reconfigure {
                    lock.withLock { wantsRunning = false }
                    activeCameraID = nil
                }
                throw error
            }
            session.commitConfiguration()
            activeCameraID = device.uniqueID
            lock.withLock { wantsRunning = true }
            sessionQueue.async { [self] in
                session.startRunning()
                applyFrameRate()
            }
        }
    }

    /// Current frame-rate policy.
    public var frameRate: FrameRatePolicy { lock.withLock { frameRatePolicy } }

    /// Changes the frame-rate policy; applies immediately when capture is running (no restart).
    public func setFrameRate(_ policy: FrameRatePolicy) {
        let changed = lock.withLock { () -> Bool in
            defer { frameRatePolicy = policy }
            return frameRatePolicy != policy
        }
        guard changed else { return }
        sessionQueue.async { [self] in
            if lock.withLock({ wantsRunning }) { applyFrameRate() }
        }
    }

    /// Pins (or releases) the device frame duration per the policy. Runs on `sessionQueue`, after the session is
    /// running: a session reconfigure can reset the duration, so this is re-applied after every (re)start.
    private func applyFrameRate() {
        guard let device = input?.device else { return }
        let policy = lock.withLock { frameRatePolicy }
        let ranges = device.activeFormat.videoSupportedFrameRateRanges.map { $0.minFrameRate...$0.maxFrameRate }
        let target = FrameRatePolicy.targetFPS(for: policy, supported: ranges)
        lock.withLock { activeDevice = device }
        guard (try? device.lockForConfiguration()) != nil else { return }
        defer { device.unlockForConfiguration() }
        if #available(macOS 15, *), device.isAutoVideoFrameRateEnabled { device.isAutoVideoFrameRateEnabled = false }
        if let target {
            let duration = CMTime(value: Int64((600 / target).rounded()), timescale: 600)
            device.activeVideoMaxFrameDuration = duration
            device.activeVideoMinFrameDuration = duration
        } else {
            device.activeVideoMaxFrameDuration = .invalid
            device.activeVideoMinFrameDuration = .invalid
        }
    }

    /// Capture queue: re-applies the locked duration if the device reset it.
    private func verifyFrameRate() {
        framesSinceRateCheck += 1
        guard framesSinceRateCheck >= Self.rateCheckInterval else { return }
        framesSinceRateCheck = 0
        let (policy, device) = lock.withLock { (frameRatePolicy, activeDevice) }
        guard let device else { return }
        let ranges = device.activeFormat.videoSupportedFrameRateRanges.map { $0.minFrameRate...$0.maxFrameRate }
        let target = FrameRatePolicy.targetFPS(for: policy, supported: ranges)
        let minD = CMTimeGetSeconds(device.activeVideoMinFrameDuration)
        let maxD = CMTimeGetSeconds(device.activeVideoMaxFrameDuration)
        if FrameRatePolicy.needsReapply(targetFPS: target, minDuration: minD, maxDuration: maxD) {
            sessionQueue.async { [self] in applyFrameRate() }
        }
    }

    private func configureSession(with device: AVCaptureDevice) throws {
        if let input { session.removeInput(input) }
        if let output { session.removeOutput(output) }

        let newInput = try AVCaptureDeviceInput(device: device)
        guard session.canAddInput(newInput) else { throw DeskCameraError.cannotAddInput }
        session.addInput(newInput)
        input = newInput

        if let format = device.formats.first(where: {
            let d = CMVideoFormatDescriptionGetDimensions($0.formatDescription)
            return d.width == 1920 && d.height == 1440
        }) {
            try device.lockForConfiguration()
            device.activeFormat = format
            device.unlockForConfiguration()
        }

        let out = AVCaptureVideoDataOutput()
        var settings: [String: Any] = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
        if configuration.hardwareScaling {
            let d = CMVideoFormatDescriptionGetDimensions(device.activeFormat.formatDescription)
            if d.width > 0, d.height > 0 {
                let w = configuration.analysisWidth
                settings[kCVPixelBufferWidthKey as String] = w
                settings[kCVPixelBufferHeightKey as String] = Int(
                    (Double(d.height) * Double(w) / Double(d.width)).rounded())
            }
        }
        out.videoSettings = settings
        out.alwaysDiscardsLateVideoFrames = true
        out.setSampleBufferDelegate(self, queue: queue)
        guard session.canAddOutput(out) else { throw DeskCameraError.cannotAddOutput }
        session.addOutput(out)
        output = out
    }

    /// Stops capture.
    public func stop() {
        sessionQueue.async { [self] in
            lock.withLock { wantsRunning = false }
            activeCameraID = nil
            lock.withLock {
                activeDevice = nil
                rateStatsStale = true
            }
            session.stopRunning()
        }
    }

    public func captureOutput(
        _ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection
    ) {
        let delivered = CACurrentMediaTime()
        guard let buffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        let time = CMTimeGetSeconds(pts)
        if lock.withLock({ () -> Bool in
            defer { rateStatsStale = false }; return rateStatsStale
        }) {
            lastPTS = nil
            cameraFPS = 0
        }
        if let last = lastPTS, time > last {
            cameraFPS = FrameRatePolicy.rolling(previous: cameraFPS, instant: 1 / (time - last))
        }
        lastPTS = time
        verifyFrameRate()
        let hostPTS = CMSyncConvertTime(
            pts, from: session.synchronizationClock ?? CMClockGetHostTimeClock(), to: CMClockGetHostTimeClock())
        let hostTime = CMTimeGetSeconds(hostPTS)
        onPreviewFrame?(buffer, time)
        let handler = onFrame
        let timedHandler = onFrameTimed
        let (sourceHandler, copySource) = lock.withLock { (self.sourceHandler, copiesSourceFrames_) }
        guard handler != nil || timedHandler != nil || sourceHandler != nil else { return }
        guard let image = PixelBufferConversion.bgraImage(from: buffer, width: configuration.analysisWidth) else {
            return
        }
        var hands: [HandObservation] = []
        if configuration.detectHands {
            // The analysis copy, so live tracking and recordings (which store this image) see the same detector input.
            hands = (try? detector.detect(in: image)) ?? []
        }
        let frame = FrameInput(timestamp: time, image: image, hands: hands)
        var source: BGRAImage?
        if copySource, sourceHandler != nil {
            // Native size; the analysis image is already that when the buffer is analysis-sized.
            source = CVPixelBufferGetWidth(buffer) == image.width ? image : PixelBufferConversion.copyBGRA(buffer)
        }
        let done = CACurrentMediaTime()
        handler?(frame)
        let timing = CaptureTiming(
            cameraDelay: delivered - hostTime, processing: done - delivered, cameraFPS: cameraFPS)
        timedHandler?(frame, timing)
        sourceHandler?(frame, source, timing)
    }
}
