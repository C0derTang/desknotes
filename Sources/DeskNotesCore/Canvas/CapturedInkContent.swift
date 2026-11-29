import Foundation

/// Where desk space lay on the canvas when captured ink was laid: desk space [0, 1]² maps onto the canvas rectangle
/// `canvasMin`…`canvasMax` (what the view showed then), drawn in `color`. Stored in canvas space, so the ink follows
/// later pans and zooms exactly like the strokes drawn at the same time.
public struct CapturedInkPlacement: Sendable, Codable, Hashable {
    /// Canvas point desk (0, 0) maps to.
    public var canvasMin: Vec2
    /// Canvas point desk (1, 1) maps to.
    public var canvasMax: Vec2
    /// Ink color.
    public var color: RGBAColor

    /// Creates a placement.
    public init(canvasMin: Vec2, canvasMax: Vec2, color: RGBAColor) {
        self.canvasMin = canvasMin
        self.canvasMax = canvasMax
        self.color = color
    }

    /// Desk space as a view of `viewSize` points shows it through `viewport` (the mapping `CanvasDocument.apply` uses
    /// for tracked ink).
    public init(viewport: Viewport, viewSize: Vec2, color: RGBAColor) {
        self.init(canvasMin: viewport.toCanvas(.zero), canvasMax: viewport.toCanvas(viewSize), color: color)
    }

    /// Canvas point of desk point `desk`.
    public func canvasPoint(desk: Vec2) -> Vec2 { canvasMin + desk * (canvasMax - canvasMin) }

    /// Desk point of canvas point `canvas`.
    public func deskPoint(canvas: Vec2) -> Vec2 {
        let span = canvasMax - canvasMin
        guard span.x != 0, span.y != 0 else { return Vec2(-1, -1) }
        return (canvas - canvasMin) / span
    }
}

/// Captured ink pixels with one placement and one owner.
public struct CapturedInkPatch: Sendable, Codable, Equatable {
    /// Where the raster lies on the canvas.
    public var placement: CapturedInkPlacement
    /// Size of the desk raster the pixel indices refer to.
    public var rasterWidth: Int
    public var rasterHeight: Int
    /// The tracked stroke credited with this ink (shown, undone and redone with it); nil = page ink.
    public var strokeID: UUID?
    /// Raster pixel indices (`y * rasterWidth + x`), parallel to `alpha`.
    public var pixels: [Int32]
    /// Ink opacity per pixel (> 0).
    public var alpha: [UInt8]

    /// Creates a patch.
    public init(
        placement: CapturedInkPlacement, rasterWidth: Int, rasterHeight: Int, strokeID: UUID?, pixels: [Int32] = [],
        alpha: [UInt8] = []
    ) {
        self.placement = placement
        self.rasterWidth = rasterWidth
        self.rasterHeight = rasterHeight
        self.strokeID = strokeID
        self.pixels = pixels
        self.alpha = alpha
    }

    /// Same raster, placement and owner (the two can be stored as one patch).
    func canMerge(with other: CapturedInkPatch) -> Bool {
        strokeID == other.strokeID && rasterWidth == other.rasterWidth && rasterHeight == other.rasterHeight
            && placement == other.placement
    }

    /// Same raster and placement (the two can be drawn as one layer).
    func sharesSheet(with other: CapturedInkPatch) -> Bool {
        rasterWidth == other.rasterWidth && rasterHeight == other.rasterHeight && placement == other.placement
    }
}

extension CanvasDocument {
    /// The visible captured ink as one layer per placement, each cropped to the pixels that have ink.
    public func capturedInkLayers() -> [CapturedInkLayer] {
        var sheets: [[CapturedInkPatch]] = []
        for patch in visibleCapturedInk {
            if let k = sheets.firstIndex(where: { $0[0].sharesSheet(with: patch) }) {
                sheets[k].append(patch)
            } else {
                sheets.append([patch])
            }
        }
        return sheets.compactMap(Self.layer(of:))
    }

    /// The patches (same sheet) as one layer cropped to their pixels; nil when nothing is inside the raster.
    private static func layer(of patches: [CapturedInkPatch]) -> CapturedInkLayer? {
        let first = patches[0]
        let w = first.rasterWidth
        let h = first.rasterHeight
        guard w > 0, h > 0 else { return nil }
        var x0 = w
        var y0 = h
        var x1 = -1
        var y1 = -1
        for patch in patches {
            for p in patch.pixels where p >= 0 && Int(p) < w * h {
                let x = Int(p) % w
                let y = Int(p) / w
                x0 = min(x0, x)
                x1 = max(x1, x)
                y0 = min(y0, y)
                y1 = max(y1, y)
            }
        }
        guard x1 >= x0, y1 >= y0 else { return nil }
        let cw = x1 - x0 + 1
        let ch = y1 - y0 + 1
        var alpha = [UInt8](repeating: 0, count: cw * ch)
        for patch in patches {
            for (i, p) in patch.pixels.enumerated() where p >= 0 && Int(p) < w * h {
                let k = (Int(p) / w - y0) * cw + Int(p) % w - x0
                alpha[k] = max(alpha[k], patch.alpha[i])
            }
        }
        let placement = first.placement
        let lo = placement.canvasPoint(desk: Vec2(Double(x0) / Double(w), Double(y0) / Double(h)))
        let hi = placement.canvasPoint(desk: Vec2(Double(x1 + 1) / Double(w), Double(y1 + 1) / Double(h)))
        return CapturedInkLayer(
            width: cw, height: ch, alpha: alpha, color: placement.color, canvasMin: lo, canvasMax: hi)
    }

    /// The committed strokes credited with captured ink, as shown over it: each keeps only the parts with none of
    /// *its own* captured ink within about `radius` raster pixels (it is replaced where its ink was captured, and
    /// nowhere else); `[]` = replaced entirely. Strokes owning fewer than `minCredits` visible pixels, and strokes
    /// that keep every point, are left out (drawn unchanged). Only a stroke's own ink counts — never page ink or other
    /// strokes' ink — so ink credited to a neighbor can never hide a stroke, or part of one, whose own ink was not
    /// captured. Parts keep their stroke's id.
    public func strokeRemaindersOverCapturedInk(minCredits: Int = 6, radius: Int = 12) -> [UUID: [Stroke]] {
        guard !capturedInk.isEmpty else { return [:] }
        var own: [UUID: [CapturedInkPatch]] = [:]
        for patch in capturedInk {
            if let id = patch.strokeID { own[id, default: []].append(patch) }
        }
        var out: [UUID: [Stroke]] = [:]
        for stroke in strokes {
            guard let patches = own[stroke.id] else { continue }
            if let parts = Self.remainder(of: stroke, ownInk: patches, minCredits: minCredits, radius: radius) {
                out[stroke.id] = parts
            }
        }
        return out
    }

    /// `stroke` as shown over its own captured ink `ownInk` (see `strokeRemaindersOverCapturedInk`); nil = drawn
    /// unchanged.
    public static func remainder(of stroke: Stroke, ownInk: [CapturedInkPatch], minCredits: Int = 6, radius: Int = 12)
        -> [Stroke]?
    {
        let count = ownInk.reduce(0) { $0 + $1.pixels.count }
        guard count >= minCredits, !stroke.points.isEmpty else { return nil }
        let coverage = InkCoverage(ownInk, radius: max(radius, 1))
        let covered = stroke.points.map { coverage.hasInk(near: $0.position) }
        guard covered.contains(true) else { return nil }
        return uncoveredParts(of: stroke, covered: covered)
    }

    /// Runs of `stroke` around its uncovered points (each run reaches one point into the covered neighbors, so the
    /// remainder joins the captured ink).
    private static func uncoveredParts(of stroke: Stroke, covered: [Bool]) -> [Stroke] {
        let n = stroke.points.count
        var parts: [Stroke] = []
        var run: [StrokePoint] = []
        for i in 0..<n {
            let near = !covered[i] || (i > 0 && !covered[i - 1]) || (i < n - 1 && !covered[i + 1])
            if near {
                run.append(stroke.points[i])
            } else if !run.isEmpty {
                parts.append(Stroke(id: stroke.id, color: stroke.color, baseWidth: stroke.baseWidth, points: run))
                run = []
            }
        }
        if !run.isEmpty {
            parts.append(Stroke(id: stroke.id, color: stroke.color, baseWidth: stroke.baseWidth, points: run))
        }
        return parts
    }

    /// The committed strokes as shown over the visible captured ink (see `strokeRemaindersOverCapturedInk`), in order.
    public func strokesShownOverCapturedInk() -> [Stroke] {
        let remainders = strokeRemaindersOverCapturedInk()
        guard !remainders.isEmpty else { return strokes }
        return strokes.flatMap { remainders[$0.id] ?? [$0] }
    }
}

/// Sparse coarse occupancy of some patches' ink: cells of `cell` raster pixels per sheet, so "ink within about r
/// pixels" is a small window lookup.
struct InkCoverage {
    private struct Sheet {
        var placement: CapturedInkPlacement
        var rasterWidth: Int
        var rasterHeight: Int
        var cells: Set<Int>
    }

    private let cell: Int
    private let reach: Int
    private var sheets: [Sheet] = []

    init(_ patches: [CapturedInkPatch], radius: Int) {
        cell = max(radius / 3, 1)
        reach = (radius + cell - 1) / cell
        for patch in patches where patch.rasterWidth > 0 && patch.rasterHeight > 0 {
            var k = sheets.firstIndex { s in
                s.placement == patch.placement && s.rasterWidth == patch.rasterWidth
                    && s.rasterHeight == patch.rasterHeight
            }
            if k == nil {
                sheets.append(
                    Sheet(
                        placement: patch.placement, rasterWidth: patch.rasterWidth, rasterHeight: patch.rasterHeight,
                        cells: []))
                k = sheets.count - 1
            }
            let w = patch.rasterWidth
            let n = w * patch.rasterHeight
            let columns = (w + cell - 1) / cell
            for p in patch.pixels where p >= 0 && Int(p) < n {
                sheets[k!].cells.insert(Int(p) / w / cell * columns + Int(p) % w / cell)
            }
        }
    }

    /// Whether ink lies within `reach` cells of canvas point `canvas`.
    func hasInk(near canvas: Vec2) -> Bool {
        for sheet in sheets where hasInk(near: canvas, in: sheet) { return true }
        return false
    }

    private func hasInk(near canvas: Vec2, in sheet: Sheet) -> Bool {
        let desk = sheet.placement.deskPoint(canvas: canvas)
        let rx = desk.x * Double(sheet.rasterWidth)
        let ry = desk.y * Double(sheet.rasterHeight)
        guard rx.isFinite, ry.isFinite else { return false }
        let columns = (sheet.rasterWidth + cell - 1) / cell
        let rows = (sheet.rasterHeight + cell - 1) / cell
        let span = Double(reach * cell)
        guard rx >= -span, ry >= -span, rx < Double(sheet.rasterWidth) + span, ry < Double(sheet.rasterHeight) + span
        else { return false }
        let cx = Int((rx / Double(cell)).rounded(.down))
        let cy = Int((ry / Double(cell)).rounded(.down))
        let y0 = max(cy - reach, 0)
        let y1 = min(cy + reach, rows - 1)
        let x0 = max(cx - reach, 0)
        let x1 = min(cx + reach, columns - 1)
        guard y0 <= y1, x0 <= x1 else { return false }
        for y in y0...y1 {
            for x in x0...x1 where sheet.cells.contains(y * columns + x) { return true }
        }
        return false
    }
}

extension CanvasDocument {
    /// What an export shows: the visible captured ink layers, and the strokes as shown over them.
    public func exportContent() -> (inkLayers: [CapturedInkLayer], strokes: [Stroke]) {
        let layers = capturedInkLayers()
        guard !layers.isEmpty else { return ([], strokes) }
        return (layers, strokesShownOverCapturedInk())
    }

    /// Canvas bounds of everything an export shows (strokes padded by half their width, and captured ink); nil when
    /// there is nothing.
    public func exportBounds() -> Stroke.Bounds? {
        let (layers, shown) = exportContent()
        var boxes: [Stroke.Bounds] = []
        for s in shown {
            guard let b = s.bounds else { continue }
            let pad = Vec2(repeating: s.baseWidth / 2)
            boxes.append(Stroke.Bounds(min: b.min - pad, max: b.max + pad))
        }
        for layer in layers { boxes.append(Stroke.Bounds(min: layer.canvasMin, max: layer.canvasMax)) }
        guard var out = boxes.first else { return nil }
        for b in boxes.dropFirst() {
            out.min = Vec2(Swift.min(out.min.x, b.min.x), Swift.min(out.min.y, b.min.y))
            out.max = Vec2(Swift.max(out.max.x, b.max.x), Swift.max(out.max.y, b.max.y))
        }
        return out
    }

    /// A document (no history, no captured ink) holding `strokes` moved by `delta`, in order.
    public static func translated(_ strokes: [Stroke], by delta: Vec2) -> CanvasDocument {
        var out = CanvasDocument()
        for s in strokes {
            guard let first = s.points.first else { continue }
            out.beginStroke(at: first.position + delta, time: first.time, color: s.color, width: s.baseWidth)
            for p in s.points.dropFirst() { out.extendStroke(to: p.position + delta, time: p.time) }
            out.endStroke()
        }
        return out
    }
}

extension SVGExport {
    /// SVG of the canvas region `origin`…`origin + size` as the app shows it: visible captured ink under the strokes
    /// (parts replaced by captured ink left out).
    public static func svg(canvasOf doc: CanvasDocument, origin: Vec2, size: Vec2) -> String {
        let (layers, shown) = doc.exportContent()
        let shifted = layers.map { $0.translated(by: -origin) }
        return svg(for: CanvasDocument.translated(shown, by: -origin), size: size, inkLayers: shifted)
    }
}
