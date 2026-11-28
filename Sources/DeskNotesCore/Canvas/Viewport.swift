import Foundation

/// Canvas space ↔ view space: view = (canvas - origin) * scale.
public struct Viewport: Sendable, Codable, Equatable {
    /// Canvas point shown at view (0, 0).
    public var origin: Vec2
    /// View points per canvas point.
    public var scale: Double
    public var minScale: Double = 0.1
    public var maxScale: Double = 20

    /// Creates a viewport.
    public init(origin: Vec2 = .zero, scale: Double = 1) {
        self.origin = origin
        self.scale = scale
    }

    /// Canvas → view.
    public func toView(_ canvas: Vec2) -> Vec2 { (canvas - origin) * scale }

    /// View → canvas.
    public func toCanvas(_ view: Vec2) -> Vec2 { view / scale + origin }

    /// Pan by a delta in VIEW points (content follows the finger: positive delta moves content right/down).
    public mutating func pan(byView delta: Vec2) {
        guard delta.x.isFinite && delta.y.isFinite else { return }
        origin -= delta / scale
    }

    /// Zoom by a factor keeping the canvas point under `anchorView` fixed; clamps to [minScale, maxScale].
    public mutating func zoom(by factor: Double, anchorView: Vec2) {
        guard factor.isFinite && factor > 0 else { return }
        let anchorCanvas = toCanvas(anchorView)
        scale = Swift.min(Swift.max(scale * factor, minScale), maxScale)
        origin = anchorCanvas - anchorView / scale
    }

    /// Fit the given canvas rect into a view of `viewSize` with padding (view points) on every side.
    public mutating func fit(min lo: Vec2, max hi: Vec2, viewSize: Vec2, padding: Double) {
        let size = hi - lo
        let availW = Swift.max(viewSize.x - 2 * padding, 1e-6)
        let availH = Swift.max(viewSize.y - 2 * padding, 1e-6)
        let sx = size.x > 1e-12 ? availW / size.x : Double.infinity
        let sy = size.y > 1e-12 ? availH / size.y : Double.infinity
        var s = Swift.min(sx, sy)
        if !s.isFinite { s = scale }
        scale = Swift.min(Swift.max(s, minScale), maxScale)
        let center = (lo + hi) / 2
        origin = center - (viewSize / 2) / scale
    }
}
