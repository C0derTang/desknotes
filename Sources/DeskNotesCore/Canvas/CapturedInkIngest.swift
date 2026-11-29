import Foundation

/// Turns `TrackingOutput.capturedInk` updates into canvas content (`CapturedInkPatch`es for
/// `CanvasDocument.addCapturedInk`).
///
/// - New pixels are found against a mirror of the engine's desk raster (updates carry whole tiles, and captured ink
///   never disappears), so each pixel is added once.
/// - Owners: the engine reports per-stroke pixel counts, not which pixels, and its credits can go to the wrong
///   stroke (the next letter's). So the counts only set this update's budget: each new pixel goes to the nearest
///   recent tracked stroke of all (desk distance to its polyline, at most `maxCreditDistance`) — credited or not, never
///   to a farther credited one — nearest pixels first, while the budget lasts; the rest is page ink. Strokes are keyed
///   by engine ordinal and mapped to canvas stroke ids, never by index into `CanvasDocument.strokes`.
/// - Placement: credited ink is placed where the view showed desk space when its stroke began (where the stroke was
///   drawn); page ink where the view showed it when the pen last passed by (`penSeen`, the last `penHistory`
///   samples), else where it shows it now. Capture confirms ink late, often as the hand moves off and a pan starts.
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
        /// Pen samples remembered for placing page ink (about 2 s at 30 fps).
        public var penHistory = 60

        /// Default parameters.
        public init() {}
    }

    private struct StrokeRecord: Sendable {
        var id: UUID?
        var placement: CapturedInkPlacement
        var desk: [Vec2]
        var lo: Vec2
        var hi: Vec2
    }

    private struct PenSample: Sendable {
        var desk: Vec2
        var placement: CapturedInkPlacement
    }

    /// Tuning.
    public var parameters: Parameters
    private var mirror: [UInt8] = []
    private var mirrorWidth = 0
    private var mirrorHeight = 0
    private var strokes: [Int: StrokeRecord] = [:]
    private var activeOrdinal: Int?
    private var pen: [PenSample] = []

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
        pen = []
    }

    /// The pen (hover-filtered tip) was at desk point `desk` this frame, with desk space shown at `placement`.
    public mutating func penSeen(at desk: Vec2, placement: CapturedInkPlacement) {
        guard desk.x.isFinite, desk.y.isFinite else { return }
        pen.append(PenSample(desk: desk, placement: placement))
        if pen.count > parameters.penHistory { pen.removeFirst(pen.count - max(parameters.penHistory, 0)) }
    }

    /// The engine's stroke `ordinal` began at desk point `desk`, as canvas stroke `id` (nil when the canvas did not
    /// take it), drawn with desk space at `placement`.
    public mutating func strokeBegan(ordinal: Int, id: UUID?, at desk: Vec2, placement: CapturedInkPlacement) {
        strokes[ordinal] = StrokeRecord(id: id, placement: placement, desk: [desk], lo: desk, hi: desk)
        activeOrdinal = ordinal
        if strokes.count > parameters.maxStrokes, let oldest = strokes.keys.min() { strokes[oldest] = nil }
    }

    /// The active engine stroke moved to desk point `desk`.
    public mutating func strokeMoved(to desk: Vec2) {
        guard let k = activeOrdinal else { return }
        guard strokes[k] != nil else { return }
        strokes[k]!.desk.append(desk)
        strokes[k]!.lo = Vec2(min(strokes[k]!.lo.x, desk.x), min(strokes[k]!.lo.y, desk.y))
        strokes[k]!.hi = Vec2(max(strokes[k]!.hi.x, desk.x), max(strokes[k]!.hi.y, desk.y))
    }

    /// The active engine stroke ended.
    public mutating func strokeEnded() { activeOrdinal = nil }

    /// The canvas patches for `update`; page ink the pen did not pass by recently is placed at `placement`.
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
            let site = record?.placement ?? pagePlacement(pixel.index, width: w, height: h) ?? placement
            let patch = CapturedInkPatch(
                placement: site, rasterWidth: w, rasterHeight: h, strokeID: record?.id)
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

    /// Engine ordinal per pixel (nil = page ink): the nearest recent stroke within `maxCreditDistance`, nearest
    /// pixels first, for as many pixels as the engine credited in total.
    private func assignOwners(_ pixels: [Int32], credits: [Int: Int], width w: Int, height h: Int) -> [Int?] {
        var owners = [Int?](repeating: nil, count: pixels.count)
        var budget = credits.values.reduce(0) { $0 + max($1, 0) }
        guard budget > 0, !strokes.isEmpty else { return owners }
        let maxDistance = parameters.maxCreditDistance * Double(w)
        let scale = Vec2(Double(w), Double(h))
        let lines = strokes.keys.sorted().map { k in
            (
                ordinal: k, line: strokes[k]!.desk.map { $0 * scale }, lo: strokes[k]!.lo * scale,
                hi: strokes[k]!.hi * scale
            )
        }
        var nearest: [(distance: Double, pixel: Int, ordinal: Int)] = []
        for (i, p) in pixels.enumerated() {
            let point = Vec2(Double(Int(p) % w) + 0.5, Double(Int(p) / w) + 0.5)
            var best = maxDistance
            var owner: Int?
            for s in lines {
                guard point.x >= s.lo.x - best, point.x <= s.hi.x + best, point.y >= s.lo.y - best,
                    point.y <= s.hi.y + best
                else { continue }
                let d = Self.distance(from: point, to: s.line)
                if d <= best {
                    best = d
                    owner = s.ordinal
                }
            }
            if let owner { nearest.append((best, i, owner)) }
        }
        nearest.sort { a, b in a.distance != b.distance ? a.distance < b.distance : a.pixel < b.pixel }
        for pair in nearest {
            guard budget > 0 else { break }
            owners[pair.pixel] = pair.ordinal
            budget -= 1
        }
        return owners
    }

    /// Placement of the most recent pen sample within `maxCreditDistance` of page pixel `index`, if any.
    private func pagePlacement(_ index: Int32, width w: Int, height h: Int) -> CapturedInkPlacement? {
        let maxDistance = parameters.maxCreditDistance * Double(w)
        let point = Vec2(Double(Int(index) % w) + 0.5, Double(Int(index) / w) + 0.5)
        let scale = Vec2(Double(w), Double(h))
        for sample in pen.reversed() where (sample.desk * scale).distance(to: point) <= maxDistance {
            return sample.placement
        }
        return nil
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
