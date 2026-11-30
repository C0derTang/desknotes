import AVFoundation
import AppKit
import DeskNotesCapture
import DeskNotesCore
import SwiftUI

/// Camera / tracking pipeline status shown in the inspector.
enum CameraStatus: Equatable {
    case idle
    case starting
    case running
    case denied
    case failed(String)
}

/// Observable app state: the drawing, the viewport, pen settings, camera, calibration and tracking state.
@MainActor
final class AppModel: ObservableObject {
    @Published var document = CanvasDocument()
    @Published var viewport = Viewport(origin: .zero, scale: 1)
    @Published var penColor: RGBAColor = .black
    @Published var penWidth: Double = 3
    @Published var selectedCameraID: String? {
        didSet { if oldValue != selectedCameraID { onCameraSelectionChanged?(selectedCameraID) } }
    }
    @Published var showCameraPreview =
        UserDefaults.standard.object(forKey: "DeskNotes.showCameraPreview") as? Bool ?? true
    {
        didSet {
            controller.setPreviewEnabled(showCameraPreview)
            UserDefaults.standard.set(showCameraPreview, forKey: "DeskNotes.showCameraPreview")
        }
    }
    /// Whether recordings keep the camera's full-resolution frames (persisted). Tracking still runs on the analysis copy.
    @Published var recordFullResolution =
        UserDefaults.standard.object(forKey: "DeskNotes.recordFullResolution")
        as? Bool ?? true
    {
        didSet { UserDefaults.standard.set(recordFullResolution, forKey: "DeskNotes.recordFullResolution") }
    }
    @Published var showDebugOverlay = UserDefaults.standard.bool(forKey: "DeskNotes.showDebugOverlay") {
        didSet { UserDefaults.standard.set(showDebugOverlay, forKey: "DeskNotes.showDebugOverlay") }
    }
    /// Camera frame-rate policy (persisted). Changing it applies live, ends any tracker stroke and resets the engine.
    @Published var frameRate = AppModel.storedFrameRate {
        didSet {
            guard frameRate != oldValue else { return }
            UserDefaults.standard.set(frameRate.rawValue, forKey: "DeskNotes.frameRate")
            cancelActiveStroke()
            controller.setFrameRate(frameRate)
            controller.requestReset()
        }
    }
    private static var storedFrameRate: FrameRatePolicy {
        UserDefaults.standard.string(forKey: "DeskNotes.frameRate").flatMap(FrameRatePolicy.init(rawValue:))
            ?? .locked30
    }
    @Published var showInspector = true
    /// Cursor position while hovering the canvas. A separate object so hover moves do not invalidate views that
    /// observe `AppModel` (toolbar, inspector, committed strokes).
    let hover = HoverState()
    /// Smoothed-polyline cache for committed strokes.
    let strokeCache = StrokeRenderCache()
    /// Captured-ink images and the strokes they replace, per document revision.
    let inkCache = CapturedInkRenderCache()
    /// Throttled live tracking data for the preview / debug overlay (separate object: it changes ~15×/s).
    let tracking = TrackingState()
    @Published private(set) var cameras: [CameraInfo] = []
    @Published private(set) var cameraStatus: CameraStatus = .idle

    /// Tracking settings (pen-down mode, tip mode, contact thresholds); persisted and pushed to the engine live.
    @Published var trackingSettings: TrackingSettings {
        didSet {
            let valid = trackingSettings.validated()
            if valid != trackingSettings { trackingSettings = valid }
            guard trackingSettings != oldValue else { return }
            SettingsStore.save(trackingSettings)
            controller.update(settings: trackingSettings)
            if trackingSettings.penDownMode != .external { setSpaceHeld(false) }
        }
    }
    /// Desk calibration; persisted and pushed to the engine live (the engine resets, dropping any active stroke).
    @Published var calibration: Calibration {
        didSet {
            guard calibration != oldValue else { return }
            SettingsStore.save(calibration)
            deskMapping = calibration.makeMapping()
            controller.update(mapping: deskMapping)
        }
    }
    /// Image → desk mapping built from `calibration`.
    private(set) var deskMapping: any DeskMapping
    /// Corner handles are shown on the preview.
    @Published var isEditingCalibration = false
    /// The next click on the preview samples the marker color.
    @Published var isPickingMarkerColor = false
    /// Result of the last calibration action (e.g. "No paper found").
    @Published var calibrationMessage: String?
    @Published private(set) var isDetectingPaper = false
    @Published private(set) var isRecording = false
    @Published private(set) var recordingMessage: String?
    /// Space is held while `PenDownMode.external` is active.
    @Published private(set) var spaceHeld = false

    private let controller: TrackingController
    private var keyMonitor: Any?
    /// Turns the engine's captured-ink updates into document content (one capture session at a time).
    private var inkIngest = CapturedInkIngest()
    private var captureSession: Int?
    /// Set while refreshing devices after a disconnect so a changed selection does not auto-start another camera.
    private var suppressCaptureRestart = false

    /// Wave-3 hook: invoked when the user picks another camera (nil = default). Fires on change only — never for
    /// the initial selection made in `init`; read `selectedCameraID` to start capture explicitly at launch.
    var onCameraSelectionChanged: ((String?) -> Void)?

    /// Size of the canvas view in points, kept up to date by `CanvasView`.
    var viewSize = CGSize(width: 800, height: 600)

    init() {
        let settings = SettingsStore.loadSettings()
        let calibration = SettingsStore.loadCalibration()
        let mapping = calibration.makeMapping()
        trackingSettings = settings
        self.calibration = calibration
        deskMapping = mapping
        controller = TrackingController(settings: settings, mapping: mapping, frameRate: Self.storedFrameRate)
        controller.setPreviewEnabled(showCameraPreview)
        refreshCameras()
        if CommandLine.arguments.contains(SyntheticCameraSource.launchArgument) {
            selectedCameraID = SyntheticCameraSource.deviceID
        }
        NotificationCenter.default.addObserver(
            forName: NSWindow.didResignKeyNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.cancelActiveStroke()
                self?.setSpaceHeld(false)
            }
        }
        NotificationCenter.default.addObserver(
            forName: .AVCaptureSessionRuntimeError, object: nil, queue: .main
        ) { [weak self] note in
            let message = (note.userInfo?[AVCaptureSessionErrorKey] as? Error)?.localizedDescription
            MainActor.assumeIsolated { self?.haltCapture(status: .failed(message ?? "Camera stopped unexpectedly")) }
        }
        NotificationCenter.default.addObserver(
            forName: AVCaptureSession.wasInterruptedNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.haltCapture(status: .failed("Camera interrupted")) }
        }
        NotificationCenter.default.addObserver(
            forName: AVCaptureDevice.wasDisconnectedNotification, object: nil, queue: .main
        ) { [weak self] note in
            let id = (note.object as? AVCaptureDevice)?.uniqueID
            MainActor.assumeIsolated { self?.cameraDisconnected(id: id) }
        }
        NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.prepareForTermination() }
        }
        controller.setReceiver { [weak self] snapshot in self?.apply(snapshot) }
        onCameraSelectionChanged = { [weak self] _ in
            guard let self, !self.suppressCaptureRestart else { return }
            self.restartCapture()
        }
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .keyUp]) { [weak self] event in
            guard event.keyCode == 49 else { return event }
            let isDown = event.type == .keyDown
            let isRepeat = event.isARepeat
            let consumed = MainActor.assumeIsolated {
                self?.handleSpaceKey(isDown: isDown, isRepeat: isRepeat) ?? false
            }
            return consumed ? nil : event
        }
        startCapture()
    }

    /// Re-enumerates capture devices and picks a default when nothing valid is selected.
    func refreshCameras() {
        let real = CameraDiscovery.availableCameras()
        cameras = real + [SyntheticCameraSource.cameraInfo]
        if selectedCameraID == nil || !cameras.contains(where: { $0.id == selectedCameraID }) {
            selectedCameraID = real.first?.id
        }
    }

    // MARK: Capture

    /// Starts capture on the selected camera, asking for camera permission first if needed.
    func startCapture() {
        if selectedCameraID == SyntheticCameraSource.deviceID {
            beginCapture()
            return
        }
        switch CameraDiscovery.authorizationStatus() {
        case .authorized:
            beginCapture()
        case .notDetermined:
            cameraStatus = .starting
            Task { [weak self] in
                let granted = await CameraDiscovery.requestAccess()
                await MainActor.run {
                    guard let self else { return }
                    if granted { self.beginCapture() } else { self.cameraStatus = .denied }
                }
            }
        default:
            cameraStatus = .denied
        }
    }

    private func beginCapture() {
        guard selectedCameraID != nil else {
            cameraStatus = .failed("No camera found")
            return
        }
        cameraStatus = .starting
        let id = selectedCameraID
        Task { [weak self, controller] in
            do {
                try await controller.start(cameraID: id)
            } catch {
                self?.cameraStatus = .failed("Could not start the camera (\(error))")
            }
        }
    }

    /// Stops capture, ends any tracker stroke and restarts on the currently selected camera.
    func restartCapture() {
        cancelActiveStroke()
        controller.stop()
        tracking.clear()
        hover.pen = nil
        startCapture()
    }

    /// Stops capture after an error / interruption / disconnect: ends any tracker stroke and shows `status`.
    /// Snapshots still in flight belong to an old generation and are dropped, so the status stays put until Retry.
    private func haltCapture(status: CameraStatus) {
        cancelActiveStroke()
        controller.stop()
        hover.pen = nil
        setSpaceHeld(false)
        cameraStatus = status
    }

    /// Handles a device disconnect: halts capture if it was the active camera and refreshes the device list without
    /// auto-starting another camera (the user presses Retry or picks one).
    private func cameraDisconnected(id: String?) {
        let wasActive = id == nil || id == selectedCameraID
        if wasActive { haltCapture(status: .failed("Camera disconnected")) }
        suppressCaptureRestart = true
        refreshCameras()
        suppressCaptureRestart = false
    }

    /// App termination: close any stroke, stop capture, flush a running recording.
    private func prepareForTermination() {
        cancelActiveStroke()
        controller.stop()
        if isRecording {
            controller.stopRecordingSynchronously()
            isRecording = false
        }
    }

    /// Opens System Settings › Privacy & Security › Camera.
    func openCameraPrivacySettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Camera") {
            NSWorkspace.shared.open(url)
        }
    }

    /// Applies one frame of tracking output: ink, navigation, pen cursor, and (throttled) the preview/overlay state.
    private func apply(_ snapshot: TrackingSnapshot) {
        guard snapshot.generation == controller.currentGeneration else { return }
        if snapshot.engineWasReset { cancelActiveStroke() }
        if snapshot.captureSession != captureSession {
            inkIngest.reset()
            captureSession = snapshot.captureSession
        }
        var ordinals = snapshot.strokeOrdinals.makeIterator()
        for event in snapshot.output.ink {
            let ordinal: Int?
            if case .began = event { ordinal = ordinals.next() } else { ordinal = nil }
            applyInk(event, viewSize: viewSize)
            recordForCapture(event, ordinal: ordinal)
        }
        // Capture runs after the ink stage and before the gestures in the engine; keep that order here.
        if let tip = snapshot.output.smoothedTipDesk { inkIngest.penSeen(at: tip, placement: deskPlacement) }
        if let update = snapshot.output.capturedInk {
            for patch in inkIngest.ingest(update, placement: deskPlacement) { document.addCapturedInk(patch) }
        }
        for event in snapshot.output.navigation { applyNavigation(event, viewSize: viewSize) }
        let pen = snapshot.output.smoothedTipDesk.map { d in
            PenCursor(
                point: CGPoint(x: d.x * Double(viewSize.width), y: d.y * Double(viewSize.height)),
                isDown: activeSource == .tracker)
        }
        if hover.pen != pen { hover.pen = pen }
        if snapshot.isDisplayFrame { tracking.update(snapshot) }
        if cameraStatus != .running { cameraStatus = .running }
    }

    /// Where the canvas view shows desk space now (tracked ink and captured ink are placed through it).
    private var deskPlacement: CapturedInkPlacement {
        CapturedInkPlacement(
            viewport: viewport, viewSize: Vec2(Double(viewSize.width), Double(viewSize.height)), color: penColor)
    }

    /// Tells the captured-ink ingest which canvas stroke (if any) each engine stroke became, and where it went.
    private func recordForCapture(_ event: InkEvent, ordinal: Int?) {
        switch event {
        case .began(let desk, _):
            guard let ordinal else { return }
            let id = activeSource == .tracker ? document.activeStroke?.id : nil
            inkIngest.strokeBegan(ordinal: ordinal, id: id, at: desk, placement: deskPlacement)
        case .moved(let desk, _):
            inkIngest.strokeMoved(to: desk)
        case .ended:
            inkIngest.strokeEnded()
        }
    }

    // MARK: Pen-down key (PenDownMode.external)

    /// Space key handling; returns true when the event was consumed.
    private func handleSpaceKey(isDown: Bool, isRepeat: Bool) -> Bool {
        // Always release on key-up, whatever has focus or mode is active, so Space can never stick.
        if !isDown {
            guard spaceHeld else { return false }
            setSpaceHeld(false)
            return true
        }
        guard trackingSettings.penDownMode == .external else { return false }
        // Let text fields keep their spaces.
        if NSApp.keyWindow?.firstResponder is NSText { return false }
        if !isRepeat { setSpaceHeld(true) }
        return true
    }

    private func setSpaceHeld(_ held: Bool) {
        if spaceHeld != held { spaceHeld = held }
        controller.setExternalPenDown(held)
    }

    // MARK: Calibration

    /// Runs paper detection on the latest analysis frame and uses the result as the desk quad.
    func detectPaper() {
        guard let frame = tracking.latestFrame else {
            calibrationMessage = "No camera frame yet"
            return
        }
        isDetectingPaper = true
        calibrationMessage = nil
        Task { [weak self] in
            let corners = await Task.detached(priority: .userInitiated) { try? PaperDetector().detect(in: frame) }.value
            guard let self else { return }
            self.isDetectingPaper = false
            if let corners {
                if self.setCalibrationCorners(corners) { self.calibrationMessage = "Paper detected" }
            } else {
                self.calibrationMessage = "No paper found — drag the corners instead"
            }
        }
    }

    /// Sets the desk quad (image space, any order). Returns false (and keeps the old quad) if it is degenerate.
    @discardableResult
    func setCalibrationCorners(_ corners: [Vec2]) -> Bool {
        guard let ordered = QuadGeometry.orderCorners(corners), QuadGeometry.isConvex(ordered),
            QuadDeskMapping(corners: ordered) != nil
        else {
            calibrationMessage = "Corners must form a convex quadrilateral"
            return false
        }
        var c = calibration
        c.corners = ordered
        c.cameraID = selectedCameraID
        calibration = c
        return true
    }

    /// Uses the whole camera frame as the desk.
    func useWholeFrame() {
        var c = calibration
        c.corners = nil
        c.cameraID = selectedCameraID
        calibration = c
        calibrationMessage = nil
    }

    /// Rotates desk space by one clockwise quarter turn.
    func rotateCalibration() {
        var c = calibration
        c.rotationQuarterTurns = (c.rotationQuarterTurns + 1) % 4
        calibration = c
    }

    /// Toggles the desk-space horizontal mirror.
    func toggleMirror() {
        var c = calibration
        c.mirrored.toggle()
        calibration = c
    }

    // MARK: Color marker

    /// Sets the marker color from a 5×5 average around a normalized point of the latest analysis frame.
    func pickMarkerColor(atNormalized p: Vec2) {
        isPickingMarkerColor = false
        guard let image = tracking.latestFrame else { return }
        let cx = Int(p.x * Double(image.width)), cy = Int(p.y * Double(image.height))
        var sum = (r: 0, g: 0, b: 0)
        var n = 0
        for y in (cy - 2)...(cy + 2) where y >= 0 && y < image.height {
            for x in (cx - 2)...(cx + 2) where x >= 0 && x < image.width {
                let c = image.rgb(x: x, y: y)
                sum = (sum.r + Int(c.r), sum.g + Int(c.g), sum.b + Int(c.b))
                n += 1
            }
        }
        guard n > 0 else { return }
        trackingSettings.tip.markerColor = RGB8(r: UInt8(sum.r / n), g: UInt8(sum.g / n), b: UInt8(sum.b / n))
    }

    // MARK: Recording

    /// Starts or stops recording analyzed frames to `~/Library/Application Support/DeskNotes/Recordings/<timestamp>/`.
    func toggleRecording() {
        if isRecording {
            isRecording = false
            recordingMessage = "Finishing recording…"
            controller.stopRecording { [weak self] summary in
                self?.recordingMessage =
                    "Saved \(summary.written) frames (\(summary.dropped) dropped by the recorder, "
                    + "\(summary.missing) missing by timestamps) to \(summary.directory.path)"
            }
            return
        }
        do {
            let directory = try RecordingSink.newRecordingDirectory()
            let sink = try RecordingSink(directory: directory, fullResolution: recordFullResolution)
            try? calibration.encoded().write(to: directory.appendingPathComponent("calibration.json"))
            controller.startRecording(sink)
            isRecording = true
            recordingMessage = "Recording to \(directory.path)"
        } catch {
            recordingMessage = "Could not start recording: \(error.localizedDescription)"
        }
    }

    // MARK: Tracking-engine entry points (desk space [0,1]^2 == the visible canvas view)

    /// Applies a pen event from the tracking pipeline.
    func applyInk(_ event: InkEvent, viewSize: CGSize) {
        releaseStaleOwnership()
        switch event {
        case .began:
            guard activeSource == nil else { return }
            activeSource = .tracker
        case .moved, .ended:
            guard activeSource == .tracker else { return }
            if case .ended = event { activeSource = nil }
        }
        document.apply(
            event, viewport: viewport, viewSize: Vec2(Double(viewSize.width), Double(viewSize.height)),
            color: penColor, width: penWidth)
    }

    /// Applies a gesture event from the tracking pipeline.
    func applyNavigation(_ event: NavigationEvent, viewSize: CGSize) {
        viewport.apply(event, viewSize: Vec2(Double(viewSize.width), Double(viewSize.height)))
    }

    // MARK: Mouse / trackpad input

    private enum InkSource { case mouse, tracker }
    /// Who owns the active stroke; the other source is ignored until it ends.
    private var activeSource: InkSource?

    /// Frees ownership when the document no longer has an active stroke (cleared, or a begin that was rejected).
    private func releaseStaleOwnership() {
        if activeSource != nil && document.activeStroke == nil { activeSource = nil }
    }

    /// Ends the in-progress stroke (keeping what was drawn) and releases ownership so either source can draw again.
    /// The integration layer must call this when capture stops, the camera changes, or the engine resets mid-stroke;
    /// it is also called on clear and when the window resigns key.
    func cancelActiveStroke() {
        document.endStroke()
        activeSource = nil
    }

    func mouseDown(at p: Vec2, time: TimeInterval) {
        releaseStaleOwnership()
        guard activeSource == nil else { return }
        activeSource = .mouse
        document.beginStroke(at: viewport.toCanvas(p), time: time, color: penColor, width: penWidth)
    }

    func mouseDragged(to p: Vec2, time: TimeInterval) {
        releaseStaleOwnership()
        guard activeSource == .mouse else { return }
        document.extendStroke(to: viewport.toCanvas(p), time: time)
    }

    func mouseUp() {
        guard activeSource == .mouse else { return }
        activeSource = nil
        document.endStroke()
    }

    // MARK: Actions

    func undo() { document.undo() }
    func redo() { document.redo() }
    func clear() {
        document.clear()
        activeSource = nil
    }

    /// Zooms and pans so all strokes and captured ink are visible.
    func fitToContent() {
        var lo: Vec2?
        var hi: Vec2?
        var boxes = document.strokes.compactMap { $0.bounds }
        if let ink = inkCache.inkBounds(for: document) { boxes.append(ink) }
        for b in boxes {
            lo = lo.map { Vec2(min($0.x, b.min.x), min($0.y, b.min.y)) } ?? b.min
            hi = hi.map { Vec2(max($0.x, b.max.x), max($0.y, b.max.y)) } ?? b.max
        }
        guard let lo, let hi else {
            viewport = Viewport(origin: .zero, scale: 1)
            return
        }
        viewport.fit(
            min: lo, max: hi, viewSize: Vec2(Double(viewSize.width), Double(viewSize.height)), padding: 48)
    }
}

/// Tracked pen tip in canvas-view points, and whether it is currently inking.
struct PenCursor: Equatable {
    var point: CGPoint
    var isDown: Bool
}

/// Cursor position in view points while hovering the canvas (nil when outside), plus the tracked pen cursor.
@MainActor
final class HoverState: ObservableObject {
    @Published var point: CGPoint?
    /// Pen tip from the tracker (nil when no tip is inside the desk region).
    @Published var pen: PenCursor?
}

/// Throttled tracking data for the camera preview and debug overlay.
@MainActor
final class TrackingState: ObservableObject {
    @Published private(set) var previewImage: CGImage?
    @Published private(set) var snapshot: TrackingSnapshot?
    /// Latest analysis frame, for color picking and paper detection (not published).
    private(set) var latestFrame: BGRAImage?

    /// Publishes a display frame.
    func update(_ s: TrackingSnapshot) {
        if let image = s.previewImage { previewImage = image }
        if let frame = s.frameImage { latestFrame = frame }
        snapshot = s
    }

    /// Forgets everything (camera change / stop).
    func clear() {
        previewImage = nil
        snapshot = nil
        latestFrame = nil
    }
}
