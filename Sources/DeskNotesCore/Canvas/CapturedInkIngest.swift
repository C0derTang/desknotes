import Foundation

/// Turns `TrackingOutput.capturedInk` updates into canvas content (`CapturedInkPatch`es for
/// `CanvasDocument.addCapturedInk`).
///
/// - New pixels are found against a mirror of the engine's desk raster (updates carry whole tiles, and captured ink
///   never disappears), so each pixel is added once.
/// - Owners: the engine reports per-stroke pixel counts, not which pixels, so each new pixel goes to the nearest
///   credited stroke (desk distance to its tracked polyline, at most `maxCreditDistance`), greedily nearest first,
///   within that stroke's count; the rest is page ink. Strokes are keyed by engine ordinal and mapped to canvas
///   stroke ids, never by index into `CanvasDocument.strokes`.
/// - Placement: credited ink is placed where the view showed desk space when its stroke began (where the stroke was
///   drawn), page ink where it shows desk space now.
///
/// One instance per capture session: call `reset()` whenever the engine (and so its capture raster and, after a
/// rebuild, its stroke numbering) was reset.
public struct CapturedInkIngest: Sendable {
    /// Tuning.
    public struct Parameters: Sendable, Equatable {
        /// Farthest a pixel may be from a credited stroke's tracked polyline to go to it, as a fraction of the raster
        /// width.
        public var maxCreditDistance = 0.05
        /// Tracked strokes remembered per session (older ones get no more credit).
        public var maxStrokes = 64

        /// Default parameters.
        public init() {}
    }

    private struct StrokeRecord: Sendable {
        var id: UUID?
        var placement: CapturedInkPlacement
        var desk: [Vec2]
    }

    /// Tuning.
    public var parameters: Parameters
    private var mirror: [UInt8] = []
    private var mirrorWidth = 0
    private var mirrorHeight = 0
    private var strokes: [Int: StrokeRecord] = [:]
    private var activeOrdinal: Int?

    /// Creates an empty ingest.
    public init(parameters: Parameters = Parameters()) {
        self.parameters = parameters
    }

    /// Starts a new capture session (the engine was reset or rebuilt): forgets the raster mirror and the strokes.
    public mutating func reset() {
        mirror = []
        mirrorWidth = 0
        mirrorHeight = 0
        strokes = [:]
        activeOrdinal = nil
    }

    /// The engine's stroke `ordinal` began at desk point `desk`, as canvas stroke `id` (nil when the canvas did not
    /// take it), drawn with desk space at `placement`.
    public mutating func strokeBegan(ordinal: Int, id: UUID?, at desk: Vec2, placement: CapturedInkPlacement) {
        strokes[ordinal] = StrokeRecord(id: id, placement: placement, desk: [desk])
        activeOrdinal = ordinal
        if strokes.count > parameters.maxStrokes, let oldest = strokes.keys.min() { strokes[oldest] = nil }
    }

    /// The active engine stroke moved to desk point `desk`.
    public mutating func strokeMoved(to desk: Vec2) {
        guard let k = activeOrdinal else { return }
        strokes[k]?.desk.append(desk)
    }

    /// The active engine stroke ended.
    public mutating func strokeEnded() { activeOrdinal = nil }

    /// The canvas patches for `update`; page ink is placed at `placement`.
    public mutating func ingest(_ update: CapturedInkUpdate, placement: CapturedInkPlacement) -> [CapturedInkPatch] {
        let w = update.rasterWidth
        let h = update.rasterHeight
        guard w > 0, h > 0 else { return [] }
        if w != mirrorWidth || h != mirrorHeight {
            mirror = [UInt8](repeating: 0, count: w * h)
            mirrorWidth = w
            mirrorHeight = h
        }
        var fresh: [(index: Int32, alpha: UInt8)] = []
        for tile in update.tiles {
            for ty in 0..<tile.height {
                let y = tile.y + ty
                guard y >= 0, y < h else { continue }
                for tx in 0..<tile.width {
                    let x = tile.x + tx
                    guard x >= 0, x < w else { continue }
                    let a = tile.alpha[ty * tile.width + tx]
                    let g = y * w + x
                    guard a > 0, mirror[g] == 0 else { continue }
                    mirror[g] = a
                    fresh.append((Int32(g), a))
                }
            }
        }
        guard !fresh.isEmpty else { return [] }
        let owners = assignOwners(fresh.map(\.index), credits: update.strokeCredits, width: w, height: h)
        var patches: [CapturedInkPatch] = []
        for (i, pixel) in fresh.enumerated() {
            let record = owners[i].flatMap { strokes[$0] }
            let patch = CapturedInkPatch(
                placement: record?.placement ?? placement, rasterWidth: w, rasterHeight: h, strokeID: record?.id)
            if let k = patches.firstIndex(where: { $0.canMerge(with: patch) }) {
                patches[k].pixels.append(pixel.index)
                patches[k].alpha.append(pixel.alpha)
            } else {
                var p = patch
                p.pixels = [pixel.index]
                p.alpha = [pixel.alpha]
                patches.append(p)
            }
        }
        return patches
    }

    /// Engine ordinal per pixel (nil = page ink).
    private func assignOwners(_ pixels: [Int32], credits: [Int: Int], width w: Int, height h: Int) -> [Int?] {
        var owners = [Int?](repeating: nil, count: pixels.count)
        let credited = credits.filter { $0.value > 0 && strokes[$0.key] != nil }
        guard !credited.isEmpty else { return owners }
        let maxDistance = parameters.maxCreditDistance * Double(w)
        let scale = Vec2(Double(w), Double(h))
        var pairs: [(distance: Double, pixel: Int, ordinal: Int)] = []
        for (ordinal, _) in credited {
            let line = strokes[ordinal]!.desk.map { $0 * scale }
            for (i, p) in pixels.enumerated() {
                let point = Vec2(Double(Int(p) % w) + 0.5, Double(Int(p) / w) + 0.5)
                let d = Self.distance(from: point, to: line)
                if d <= maxDistance { pairs.append((d, i, ordinal)) }
            }
        }
        pairs.sort { a, b in
            if a.distance != b.distance { return a.distance < b.distance }
            if a.ordinal != b.ordinal { return a.ordinal < b.ordinal }
            return a.pixel < b.pixel
        }
        var remaining = credited
        for pair in pairs where owners[pair.pixel] == nil {
            guard let left = remaining[pair.ordinal], left > 0 else { continue }
            owners[pair.pixel] = pair.ordinal
            remaining[pair.ordinal] = left - 1
        }
        return owners
    }

    /// Distance from `p` to the polyline `line` (raster pixels).
    private static func distance(from p: Vec2, to line: [Vec2]) -> Double {
        guard var a = line.first else { return .infinity }
        var best = p.distance(to: a)
        for b in line.dropFirst() {
            let ab = b - a
            let len2 = ab.x * ab.x + ab.y * ab.y
            var t = 0.0
            if len2 > 0 { t = min(max(((p - a).x * ab.x + (p - a).y * ab.y) / len2, 0), 1) }
            best = min(best, p.distance(to: a + ab * t))
            a = b
        }
        return best
    }
}
