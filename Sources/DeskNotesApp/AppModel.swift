import AppKit
import DeskNotesCapture
import DeskNotesCore
import SwiftUI

/// Observable app state: the drawing, the viewport, pen settings and camera UI state.
@MainActor
final class AppModel: ObservableObject {
    @Published var document = CanvasDocument()
    @Published var viewport = Viewport(origin: .zero, scale: 1)
    @Published var penColor: RGBAColor = .black
    @Published var penWidth: Double = 3
    @Published var selectedCameraID: String? {
        didSet { if oldValue != selectedCameraID { onCameraSelectionChanged?(selectedCameraID) } }
    }
    @Published var showCameraPreview = true
    @Published var showDebugOverlay = false
    @Published var showInspector = true
    /// Cursor position in view points while hovering the canvas.
    @Published var hoverPoint: CGPoint?
    /// Latest camera frame to show in the preview pane. Wave 3 capture wiring publishes into this.
    @Published var previewImage: CGImage?
    @Published private(set) var cameras: [CameraInfo] = []

    /// Wave-3 hook: invoked when the user picks another camera (nil = default). Start/stop capture here.
    var onCameraSelectionChanged: ((String?) -> Void)?

    /// Size of the canvas view in points, kept up to date by `CanvasView`.
    var viewSize = CGSize(width: 800, height: 600)

    init() {
        refreshCameras()
    }

    /// Re-enumerates capture devices and picks a default when nothing valid is selected.
    func refreshCameras() {
        cameras = CameraDiscovery.availableCameras()
        if selectedCameraID == nil || !cameras.contains(where: { $0.id == selectedCameraID }) {
            selectedCameraID = cameras.first?.id
        }
    }

    // MARK: Tracking-engine entry points (desk space [0,1]^2 == the visible canvas view)

    /// Applies a pen event from the tracking pipeline.
    func applyInk(_ event: InkEvent, viewSize: CGSize) {
        switch event {
        case .began(let desk, let time):
            document.beginStroke(
                at: canvasPoint(desk: desk, viewSize: viewSize), time: time, color: penColor, width: penWidth)
        case .moved(let desk, let time):
            document.extendStroke(to: canvasPoint(desk: desk, viewSize: viewSize), time: time)
        case .ended:
            document.endStroke()
        }
    }

    /// Applies a gesture event from the tracking pipeline.
    func applyNavigation(_ event: NavigationEvent, viewSize: CGSize) {
        let size = Vec2(Double(viewSize.width), Double(viewSize.height))
        switch event {
        case .pan(let delta):
            viewport.pan(byView: delta * size)
        case .zoom(let scale, let anchor):
            viewport.zoom(by: scale, anchorView: anchor * size)
        case .ended:
            break
        }
    }

    private func canvasPoint(desk: Vec2, viewSize: CGSize) -> Vec2 {
        viewport.toCanvas(desk * Vec2(Double(viewSize.width), Double(viewSize.height)))
    }

    // MARK: Mouse / trackpad input

    private var mouseStrokeActive = false

    func mouseDown(at p: Vec2, time: TimeInterval) {
        mouseStrokeActive = true
        document.beginStroke(at: viewport.toCanvas(p), time: time, color: penColor, width: penWidth)
    }

    func mouseDragged(to p: Vec2, time: TimeInterval) {
        guard mouseStrokeActive else { return }
        document.extendStroke(to: viewport.toCanvas(p), time: time)
    }

    func mouseUp() {
        guard mouseStrokeActive else { return }
        mouseStrokeActive = false
        document.endStroke()
    }

    // MARK: Actions

    func undo() { document.undo() }
    func redo() { document.redo() }
    func clear() { document.clear() }

    /// Zooms and pans so all strokes are visible.
    func fitToContent() {
        var lo: Vec2?
        var hi: Vec2?
        for s in document.strokes {
            guard let b = s.bounds else { continue }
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
