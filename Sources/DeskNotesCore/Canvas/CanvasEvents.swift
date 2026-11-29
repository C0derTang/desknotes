import Foundation

extension CanvasDocument {
    /// Applies a tracker ink event (desk space [0,1]^2 == the visible view) through `viewport` onto this document.
    public mutating func apply(
        _ event: InkEvent, viewport: Viewport, viewSize: Vec2, color: RGBAColor, width: Double
    ) {
        switch event {
        case .began(let desk, let time):
            beginStroke(at: viewport.toCanvas(desk * viewSize), time: time, color: color, width: width)
        case .moved(let desk, let time):
            extendStroke(to: viewport.toCanvas(desk * viewSize), time: time)
        case .ended:
            endStroke()
        }
    }
}

extension Viewport {
    /// Applies a tracker navigation event (desk space deltas and anchors) for a view of `viewSize` points.
    public mutating func apply(_ event: NavigationEvent, viewSize: Vec2) {
        switch event {
        case .pan(let delta):
            pan(byView: delta * viewSize)
        case .zoom(let scale, let anchor):
            zoom(by: scale, anchorView: anchor * viewSize)
        case .ended:
            break
        }
    }
}
