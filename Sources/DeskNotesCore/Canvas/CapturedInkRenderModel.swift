import Foundation

/// The visible captured ink of a document as fixed-size raster tiles, plus what is left of the strokes it replaces,
/// kept up to date incrementally: while `CanvasDocument.capturedInkEpoch` stays the same only new pixels are written
/// (into their tiles, in place) and only strokes that gained ink or were just committed are re-checked; any other
/// change rebuilds from scratch. Matches `capturedInkLayers()` / `strokeRemaindersOverCapturedInk()`.
public struct CapturedInkRenderModel: Sendable {
    /// Tile edge, raster pixels.
    public static let tileSize = 128

    /// Identifies one tile: the sheet (placement + raster size) and the tile column / row in its raster.
    public struct TileKey: Sendable, Hashable {
        public var sheet: Int
        public var column: Int
        public var row: Int
    }

    /// One tile of ink.
    public struct Tile: Sendable {
        /// Tile size, raster pixels (smaller at the raster's right and bottom edges).
        public let width: Int
        public let height: Int
        /// Canvas rectangle the tile covers.
        public let canvasMin: Vec2
        public let canvasMax: Vec2
        /// Ink color.
        public let color: RGBAColor
        /// Ink opacity per tile pixel, row-major.
        public fileprivate(set) var alpha: [UInt8]

        /// Canvas bounds of the tile's inked pixels (nil when it has none).
        public var inkBounds: Stroke.Bounds? {
            var x0 = width
            var y0 = height
            var x1 = -1
            var y1 = -1
            for y in 0..<height {
                for x in 0..<width where alpha[y * width + x] > 0 {
                    x0 = min(x0, x)
                    x1 = max(x1, x)
                    y0 = min(y0, y)
                    y1 = max(y1, y)
                }
            }
            guard x1 >= 0 else { return nil }
            let cell = Vec2((canvasMax.x - canvasMin.x) / Double(width), (canvasMax.y - canvasMin.y) / Double(height))
            let lo = canvasMin + Vec2(Double(x0), Double(y0)) * cell
            let hi = canvasMin + Vec2(Double(x1 + 1), Double(y1 + 1)) * cell
            return Stroke.Bounds(min: lo, max: hi)
        }

        /// The tile as a layer (a copy, for rendering).
        public var layer: CapturedInkLayer {
            CapturedInkLayer(
                width: width, height: height, alpha: alpha, color: color, canvasMin: canvasMin, canvasMax: canvasMax)
        }
    }

    /// What `update` changed.
    public struct Changes: Sendable {
        /// Everything was rebuilt (drop anything derived from earlier tiles and remainders).
        public var rebuilt = false
        /// Tiles whose ink changed (all tiles when rebuilt).
        public var tiles: Set<TileKey> = []
        /// Strokes whose remainder was recomputed (added, changed or removed in `remainders`).
        public var strokes: Set<UUID> = []
    }

    private struct Sheet: Sendable {
        var placement: CapturedInkPlacement
        var rasterWidth: Int
        var rasterHeight: Int
    }

    /// Tiles with ink.
    public private(set) var tiles: [TileKey: Tile] = [:]
    /// Committed strokes drawn other than as they are (see `CanvasDocument.strokeRemaindersOverCapturedInk`).
    public private(set) var remainders: [UUID: [Stroke]] = [:]
    /// Pixels written since creation (for performance checks).
    public private(set) var pixelsWritten = 0

    private var epoch = -1
    private var revision = -1
    private var sheets: [Sheet] = []
    private var processed: [Int] = []
    private var processedStrokes = 0
    private var ownPatches: [UUID: [Int]] = [:]

    /// Creates an empty model.
    public init() {}

    /// Brings the model up to date with `doc`.
    @discardableResult
    public mutating func update(from doc: CanvasDocument) -> Changes {
        var changes = Changes()
        guard doc.revision != revision || doc.capturedInkEpoch != epoch else { return changes }
        if doc.capturedInkEpoch != epoch || doc.strokes.count < processedStrokes {
            self = CapturedInkRenderModel()
            changes.rebuilt = true
            epoch = doc.capturedInkEpoch
        }
        revision = doc.revision
        let patches = doc.capturedInk
        guard !patches.isEmpty || !remainders.isEmpty else {
            processedStrokes = doc.strokes.count
            return changes
        }
        var shown = Set(doc.strokes.map(\.id))
        if let id = doc.activeStroke?.id { shown.insert(id) }
        if processed.count < patches.count { processed += [Int](repeating: 0, count: patches.count - processed.count) }
        var dirtyStrokes = Set<UUID>()
        for (i, patch) in patches.enumerated() where processed[i] < patch.pixels.count {
            if let owner = patch.strokeID {
                guard shown.contains(owner) else { continue }
                if processed[i] == 0 { ownPatches[owner, default: []].append(i) }
                dirtyStrokes.insert(owner)
            }
            write(patch, from: processed[i], changed: &changes.tiles)
            processed[i] = patch.pixels.count
        }
        let committed = doc.strokes
        for s in committed[processedStrokes...] where ownPatches[s.id] != nil { dirtyStrokes.insert(s.id) }
        processedStrokes = committed.count
        guard !dirtyStrokes.isEmpty else { return changes }
        for s in committed where dirtyStrokes.contains(s.id) {
            let own = (ownPatches[s.id] ?? []).map { patches[$0] }
            remainders[s.id] = CanvasDocument.remainder(of: s, ownInk: own)
            changes.strokes.insert(s.id)
        }
        return changes
    }

    /// Writes `patch.pixels[from...]` into their tiles.
    private mutating func write(_ patch: CapturedInkPatch, from start: Int, changed: inout Set<TileKey>) {
        let w = patch.rasterWidth
        let h = patch.rasterHeight
        guard w > 0, h > 0 else { return }
        let sheet = sheetIndex(patch)
        let size = Self.tileSize
        for i in start..<patch.pixels.count {
            let p = Int(patch.pixels[i])
            guard p >= 0, p < w * h else { continue }
            let x = p % w
            let y = p / w
            let key = TileKey(sheet: sheet, column: x / size, row: y / size)
            if tiles[key] == nil { tiles[key] = makeTile(key) }
            let tileWidth = tiles[key]!.width
            let k = (y - key.row * size) * tileWidth + x - key.column * size
            let a = patch.alpha[i]
            if a > tiles[key]!.alpha[k] {
                tiles[key]!.alpha[k] = a
                changed.insert(key)
                pixelsWritten += 1
            }
        }
    }

    private mutating func sheetIndex(_ patch: CapturedInkPatch) -> Int {
        if let k = sheets.firstIndex(where: {
            $0.placement == patch.placement && $0.rasterWidth == patch.rasterWidth
                && $0.rasterHeight == patch.rasterHeight
        }) {
            return k
        }
        sheets.append(
            Sheet(placement: patch.placement, rasterWidth: patch.rasterWidth, rasterHeight: patch.rasterHeight))
        return sheets.count - 1
    }

    private func makeTile(_ key: TileKey) -> Tile {
        let sheet = sheets[key.sheet]
        let size = Self.tileSize
        let x0 = key.column * size
        let y0 = key.row * size
        let tw = min(size, sheet.rasterWidth - x0)
        let th = min(size, sheet.rasterHeight - y0)
        let w = Double(sheet.rasterWidth)
        let h = Double(sheet.rasterHeight)
        let lo = sheet.placement.canvasPoint(desk: Vec2(Double(x0) / w, Double(y0) / h))
        let hi = sheet.placement.canvasPoint(desk: Vec2(Double(x0 + tw) / w, Double(y0 + th) / h))
        return Tile(
            width: tw, height: th, canvasMin: lo, canvasMax: hi, color: sheet.placement.color,
            alpha: [UInt8](repeating: 0, count: tw * th))
    }
}
