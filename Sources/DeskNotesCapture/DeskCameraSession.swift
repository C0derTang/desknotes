import AVFoundation
import DeskNotesCore

public enum DeskCameraError: Error {
    case noCamera
    case cannotAddInput
    case cannotAddOutput
}

/// Captures Desk View frames, runs hand-pose detection, and delivers `FrameInput`s on a private serial queue.
public final class DeskCameraSession: NSObject, @unchecked Sendable, AVCaptureVideoDataOutputSampleBufferDelegate {
    public struct Configuration: Sendable {
        public var analysisWidth: Int = 960
        public var detectHands: Bool = true
        public var maxHands: Int = 2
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
    private var previewHandler: (@Sendable (CVPixelBuffer, TimeInterval) -> Void)?
    private var input: AVCaptureDeviceInput?
    private var output: AVCaptureVideoDataOutput?

    /// Called on the capture queue for every analyzed frame. Must be cheap or hop queues.
    public var onFrame: (@Sendable (FrameInput) -> Void)? {
        get { lock.withLock { frameHandler } }
        set { lock.withLock { frameHandler = newValue } }
    }

    /// Called on the capture queue with the full-resolution pixel buffer for preview (may be nil to skip).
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

    /// Starts capture. `cameraID` nil = first Desk View camera (falls back to the first video device).
    public func start(cameraID: String?) throws {
        try sessionQueue.sync {
            guard !lock.withLock({ wantsRunning }) else { return }
            let device: AVCaptureDevice
            if let cameraID {
                guard let d = AVCaptureDevice(uniqueID: cameraID) else { throw DeskCameraError.noCamera }
                device = d
            } else {
                guard let id = CameraDiscovery.availableCameras().first?.id, let d = AVCaptureDevice(uniqueID: id)
                else { throw DeskCameraError.noCamera }
                device = d
            }
            session.beginConfiguration()
            do {
                try configureSession(with: device)
            } catch {
                session.commitConfiguration()
                throw error
            }
            session.commitConfiguration()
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
        out.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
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
            session.stopRunning()
        }
    }

    public func captureOutput(
        _ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection
    ) {
        guard let buffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        let time = CMTimeGetSeconds(CMSampleBufferGetPresentationTimeStamp(sampleBuffer))
        onPreviewFrame?(buffer, time)
        guard let handler = onFrame else { return }
        guard let image = PixelBufferConversion.bgraImage(from: buffer, width: configuration.analysisWidth) else {
            return
        }
        var hands: [HandObservation] = []
        if configuration.detectHands {
            // Vision runs on the camera buffer directly (no pixel copy); measured the same cost as 960 px.
            hands = (try? detector.detect(in: buffer)) ?? []
        }
        handler(FrameInput(timestamp: time, image: image, hands: hands))
    }
}
