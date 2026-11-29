import CoreGraphics
import DeskNotesCore
import Foundation

/// Images of the visible captured ink (one per `CapturedInkRenderModel` tile, in canvas space) and the smoothed
/// remainders of the strokes it replaces. Kept up to date incrementally per document revision: only tiles that gained
/// ink get a new image and only strokes that gained ink are re-smoothed, so redraws while writing stay cheap.
final class CapturedInkRenderCache {
    /// One captured-ink image and where it goes on the canvas.
    struct Sheet {
        var canvasMin: Vec2
        var canvasMax: Vec2
        var image: CGImage
    }

    private var model = CapturedInkRenderModel()
    private var images: [CapturedInkRenderModel.TileKey: Sheet] = [:]
    private var cachedRemainders: [UUID: [(stroke: Stroke, smooth: [Vec2])]] = [:]
    /// Tile images built so far (for performance verification).
    private(set) var imagesBuilt = 0

    /// Images of the visible captured ink of `doc`.
    func sheets(for doc: CanvasDocument) -> [Sheet] {
        refresh(doc)
        return Array(images.values)
    }

    /// Whether `doc` shows any captured ink.
    func hasInk(_ doc: CanvasDocument) -> Bool {
        refresh(doc)
        return !images.isEmpty
    }

    /// Canvas bounds of the visible captured ink of `doc` (nil when there is none).
    func inkBounds(for doc: CanvasDocument) -> Stroke.Bounds? {
        refresh(doc)
        var out: Stroke.Bounds?
        for tile in model.tiles.values {
            guard let b = tile.inkBounds else { continue }
            guard let o = out else {
                out = b
                continue
            }
            out = Stroke.Bounds(
                min: Vec2(min(o.min.x, b.min.x), min(o.min.y, b.min.y)),
                max: Vec2(max(o.max.x, b.max.x), max(o.max.y, b.max.y)))
        }
        return out
    }

    /// What to draw instead of committed strokes (by id) that captured ink partly or wholly replaces (empty = none).
    func remainders(for doc: CanvasDocument) -> [UUID: [(stroke: Stroke, smooth: [Vec2])]] {
        refresh(doc)
        return cachedRemainders
    }

    private func refresh(_ doc: CanvasDocument) {
        let changes = model.update(from: doc)
        if changes.rebuilt {
            images = [:]
            cachedRemainders = [:]
        }
        for key in changes.tiles {
            guard let tile = model.tiles[key], let image = Self.image(tile.layer) else { continue }
            images[key] = Sheet(canvasMin: tile.canvasMin, canvasMax: tile.canvasMax, image: image)
            imagesBuilt += 1
        }
        for id in changes.strokes {
            cachedRemainders[id] = model.remainders[id].map { parts in
                parts.map { part in
                    (part, StrokeSmoothing.catmullRom(part.points.map(\.position), samplesPerSegment: 6))
                }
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
