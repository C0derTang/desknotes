import AVFoundation
import DeskNotesCore

public enum DeskCameraError: Error {
    case noCamera
    case cannotAddInput
    case cannotAddOutput
}

/// Latency split for one delivered frame, in seconds.
public struct CaptureTiming: Sendable, Equatable {
    /// Presentation timestamp → delivery to the app (`captureOutput` entry): sensor, ISP and driver latency.
    public var cameraDelay: TimeInterval
    /// Delivery → `onFrame` callback: scaling, readback and hand-pose cost on the capture queue.
    public var processing: TimeInterval

    public init(cameraDelay: TimeInterval, processing: TimeInterval) {
        self.cameraDelay = cameraDelay
        self.processing = processing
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
        /// Off by default: Vision on the full-res buffer is cheaper end to end and its landmark accuracy is unproven at 960.
        public var hardwareScaling: Bool = false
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
    private var previewHandler: (@Sendable (CVPixelBuffer, TimeInterval) -> Void)?
    private var activeCameraID: String?
    private var input: AVCaptureDeviceInput?
    private var output: AVCaptureVideoDataOutput?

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

    /// Called on the capture queue with the camera pixel buffer, no extra work (full-res unless `hardwareScaling`).
    public var onPreviewFrame: (@Sendable (CVPixelBuffer, TimeInterval) -> Void)? {
        get { lock.withLock { previewHandler } }
        set { lock.withLock { previewHandler = newValue } }
    }

    public init(configuration: Configuration = .init()) {
        self.configuration = configuration
        detector = HandPoseDetector(maxHands: configuration.maxHands)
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
            if action == .reconfigure { session.stopRunning() }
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
            sessionQueue.async { [session] in session.startRunning() }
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
        let hostPTS = CMSyncConvertTime(
            pts, from: session.synchronizationClock ?? CMClockGetHostTimeClock(), to: CMClockGetHostTimeClock())
        let hostTime = CMTimeGetSeconds(hostPTS)
        onPreviewFrame?(buffer, time)
        let handler = onFrame
        let timedHandler = onFrameTimed
        guard handler != nil || timedHandler != nil else { return }
        guard let image = PixelBufferConversion.bgraImage(from: buffer, width: configuration.analysisWidth) else {
            return
        }
        var hands: [HandObservation] = []
        if configuration.detectHands {
            hands = (try? detector.detect(in: buffer)) ?? []
        }
        let frame = FrameInput(timestamp: time, image: image, hands: hands)
        let done = CACurrentMediaTime()
        handler?(frame)
        timedHandler?(frame, CaptureTiming(cameraDelay: delivered - hostTime, processing: done - delivered))
    }
}
