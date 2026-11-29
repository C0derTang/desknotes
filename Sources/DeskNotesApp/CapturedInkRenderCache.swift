import CoreGraphics
import DeskNotesCore
import Foundation

/// Caches, per `CanvasDocument.revision`, the visible captured ink as images (one per placement, in canvas space)
/// and what is left of the strokes it replaces (smoothed), so redraws (pan, zoom, the live stroke) reuse them.
final class CapturedInkRenderCache {
    /// One captured-ink layer and its image.
    struct Sheet {
        var layer: CapturedInkLayer
        var image: CGImage
    }

    private var revision = -1
    private var cachedLayers: [CapturedInkLayer] = []
    private var cachedSheets: [Sheet] = []
    private var cachedRemainders: [UUID: [(stroke: Stroke, smooth: [Vec2])]] = [:]
    /// Number of rebuilds (for performance verification).
    private(set) var buildCount = 0

    /// Visible captured ink layers of `doc`.
    func layers(for doc: CanvasDocument) -> [CapturedInkLayer] {
        refresh(doc)
        return cachedLayers
    }

    /// Images of the visible captured ink of `doc`.
    func sheets(for doc: CanvasDocument) -> [Sheet] {
        refresh(doc)
        return cachedSheets
    }

    /// What to draw instead of committed strokes (by id) that captured ink partly or wholly replaces (empty = none).
    func remainders(for doc: CanvasDocument) -> [UUID: [(stroke: Stroke, smooth: [Vec2])]] {
        refresh(doc)
        return cachedRemainders
    }

    private func refresh(_ doc: CanvasDocument) {
        guard doc.revision != revision else { return }
        revision = doc.revision
        buildCount += 1
        cachedLayers = doc.capturedInkLayers()
        cachedSheets = cachedLayers.compactMap { layer in Self.image(layer).map { Sheet(layer: layer, image: $0) } }
        cachedRemainders = [:]
        guard !cachedLayers.isEmpty else { return }
        for (id, parts) in doc.strokeRemaindersOverCapturedInk() {
            cachedRemainders[id] = parts.map { part in
                (part, StrokeSmoothing.catmullRom(part.points.map(\.position), samplesPerSegment: 6))
            }
        }
    }

    /// The layer's raster as a premultiplied RGBA image (top row first).
    static func image(_ layer: CapturedInkLayer) -> CGImage? {
        guard layer.width > 0, layer.height > 0 else { return nil }
        let bytes = layer.premultipliedRGBA()
        guard let provider = CGDataProvider(data: Data(bytes) as CFData) else { return nil }
        return CGImage(
            width: layer.width, height: layer.height, bitsPerComponent: 8, bitsPerPixel: 32,
            bytesPerRow: layer.width * 4, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue), provider: provider,
            decode: nil, shouldInterpolate: true, intent: .defaultIntent)
    }
}
