import Foundation

/// What the tracker knows about the pen on one frame, for ink capture.
public struct InkCapturePen: Sendable, Equatable {
    /// Tip estimate, image space (nil when the tip was not found).
    public var tip: Vec2?
    /// Unit pixel-space pen axis from the tip toward the grip, when known.
    public var axis: Vec2?
    /// Index into `FrameInput.hands` of the pen-grip hand.
    public var handIndex: Int?
    /// The tracker is inking (a stroke is active).
    public var down: Bool
    /// Contact probability in [0, 1].
    public var probability: Double
    /// Ordinal of the active tracked stroke (engine numbering), when inking.
    public var strokeOrdinal: Int?

    /// Creates a pen reading.
    public init(
        tip: Vec2?, axis: Vec2? = nil, handIndex: Int? = nil, down: Bool, probability: Double = 0,
        strokeOrdinal: Int? = nil
    ) {
        self.tip = tip
        self.axis = axis
        self.handIndex = handIndex
        self.down = down
        self.probability = probability
        self.strokeOrdinal = strokeOrdinal
    }
}

/// Ink capture: the fresh ink the camera sees on the paper, as a desk-space raster.
///
/// The tracked stroke is too coarse for small handwriting, but the pen leaves real ink. Ink capture keeps a raster
/// (`rasterWidth × rasterHeight` over desk space [0, 1]²) in *page coordinates*: desk space as the page lay when it was
/// first seen. The page slides a few pixels under the hand, so a sub-pixel page *drift* is tracked: every frame the
/// page's frozen structure (rules, margin, holes, old and captured ink) is aligned with the frame by a Lucas–Kanade
/// step on log luma (shadows and exposure scale luma, so they cancel), pooled over the processed tiles, away from
/// hands, the pen and the fresh ink around it, and only along the directions the samples constrain. Per page pixel:
/// - a *reference* of the page (luma) as last seen, refreshed wherever the pixel is visible: it brightens on any
///   reading (something dark moved off) but darkens only on clean ones, so faint, blurred or half-covered ink never
///   fades into it;
/// - the last frame it was seen *clean*: blank paper or a faint rule, i.e. no thin dark line in the ratio image *and*
///   none in the frame (so old ink is never clean, even when a half-covered first look made it the reference);
/// - the last frame the pen *visited* it: was within `visitRadius` of the tip track (the tip estimate, else the grip
///   and the last seen pen axis) — by default at any contact probability (`lenientProbability`): pen-down detection
///   is too unreliable to gate on, while ink appearing where the pen never was is never writing.
///
/// Each frame, pixels are judged on the ratio image *q* = current / darkest reference within `slack` pixels. New ink is
/// a thin dark line in *q* (a ridge of contrast ≥ `minRidge`, at most `newRatio` of the reference), or the blurred
/// rim of captured ink (at most `rimRatio`, next to it): printed rules, margins, holes and old writing cancel out in
/// *q*, and hand and pen shadows are broad, so they do not form ridges. Pixels covered by a hand (grown hull of its
/// joints), the pen (a capsule from the tip to past the grip) or the nib (a disc around the tip) are not judged, nor
/// are pixels whose ridge test would read a covered side.
///
/// A pixel showing new ink on `confirmReadings` frames at least `confirmDistance` from the pen (near it the nib, its
/// cone and its shadow's apex are thin dark lines too), without a clean reading in between, is *decided*: when the pen
/// visited it after (or at most `visitGraceFrames` before) its last clean reading, it is captured — and stays: ink
/// never disappears; its opacity comes from how dark it got. Otherwise, once `visitWaitFrames` pass without such a
/// visit, the dark line is old (a mark uncovered after being hidden since before the pen came, a never-seen page) and
/// goes into the reference.
///
/// Work is per square tile (`tileSize` raster pixels): every frame, the tiles touching the visit corridor around the
/// pen; a budget of tiles the pen visited recently (`retainFrames`), round-robin, so ink revealed when the hand moves
/// off is found; and a budget of tiles over the whole page, round-robin, to keep the reference fresh. Storage (about
/// 21 bytes per raster pixel) is allocated once; per frame only those tiles are sampled (bilinear, through the desk
/// mapping). Pure and deterministic.
public struct InkCapture: Sendable {
    /// Tunables. Distances marked "× palm" scale with the pen hand's palm size (image pixels); raster distances are
    /// page-raster pixels.
    public struct Configuration: Sendable, Equatable {
        /// Page raster size (desk space [0, 1]² spans it).
        public var rasterWidth = 1024
        public var rasterHeight = 768
        /// Tile edge, raster pixels.
        public var tileSize = 32
        /// Ridge test half-span, raster pixels.
        public var ridgeDistance = 3
        /// Reference search slack (residual drift), raster pixels.
        public var slack = 1
        /// New ink is at most this fraction of the darkest nearby reference ...
        public var newRatio: Float = 0.8
        /// ... and a ridge of at least this contrast in the ratio image.
        public var minRidge: Float = 0.2
        /// Next to captured ink (not a rim itself), a pixel at most this fraction of the reference is new ink too: the
        /// blurred rim of the stroke.
        public var rimRatio: Float = 0.75
        /// A pixel reads clean at or above this ratio with a ridge contrast below `cleanRidge`.
        public var cleanRatio: Float = 0.9
        public var cleanRidge: Float = 0.1
        /// New-ink readings needed to decide a pixel, counted only at least `confirmDistance` (× palm; at least
        /// `minConfirmDistance` image pixels) from the pen.
        public var confirmReadings = 3
        public var confirmDistance = 0.15
        public var minConfirmDistance = 30.0
        /// Per-frame reference update rates (current darker on a clean reading / brighter).
        public var darkenRate: Float = 0.1
        public var brightenRate: Float = 0.5
        /// Frames visit only with at least this contact probability (0: the whole tip track visits).
        public var lenientProbability = 0.0
        /// Visit corridor radius around the tip track (× palm; at least `minVisitRadius` image pixels).
        public var visitRadius = 0.15
        public var minVisitRadius = 16.0
        /// New ink the pen has not visited (yet) is decided old only this many frames after it first showed: the tip
        /// track may come by late (missed tips).
        public var visitWaitFrames = 45
        /// A visit up to this many frames before the last clean reading still counts.
        public var visitGraceFrames = 30
        /// Consecutive visits up to this many frames and this far apart (× palm) are joined by a corridor segment.
        public var maxVisitGapFrames = 6
        public var maxVisitJump = 0.5
        /// Nib exclusion disc radius (× palm; at least `minTipExclusion` image pixels).
        public var tipExclusion = 0.1
        public var minTipExclusion = 10.0
        /// Pen body exclusion half-width (× palm), and how far past the grip it reaches (× tip-to-grip length).
        public var penRadius = 0.08
        public var penTail = 0.6
        /// Hand exclusion: joint hull grown by this (× palm).
        public var handMargin = 0.1
        /// A missing tip is re-estimated from the grip and the last seen pen axis for this many frames.
        public var tipMemoryFrames = 30
        /// Page drift tracking (0 disables it): each frame the drift moves by this fraction of the Lucas–Kanade step
        /// that aligns the page's structure with the frame (see `updateDrift`), from frames with at least
        /// `minAlignSamples` samples; a direction counts with an eigenvalue of at least `minAlignEigen` per sample.
        public var driftGain = 0.5
        public var minAlignEigen = 0.0002
        public var minAlignSamples = 200
        /// Alignment samples need a structure gradient of at least this (log luma per pixel: rules count), and a
        /// tile at least `minAlignPoints` of them.
        public var minAlignGradient: Float = 0.01
        public var minAlignPoints = 12
        /// Frame samples within this (× palm) of a hand or the pen are not used for alignment.
        public var alignClearance = 0.15
        /// Tiles the pen visited within this many frames stay in the round-robin.
        public var retainFrames = 450
        /// Tile budgets per frame: retained tiles, page refresh tiles (more until the page has been seen once).
        public var retainedTilesPerFrame = 10
        public var refreshTilesPerFrame = 4
        public var initialRefreshTilesPerFrame = 96

        /// Default configuration.
        public init() {}
    }

    /// What ink capture knows about one page pixel.
    struct PixelState {
        /// Page luma as last seen (-1 = never seen).
        var reference: Float = -1
        /// Last frame read clean, last frame visited, first frame of the current new-ink run.
        var clean: Int32 = InkCapture.unknown
        var visit: Int32 = InkCapture.unknown
        var firstDark: Int32 = 0
        /// New-ink readings in the current run, and the darkest ratio of the run (8-bit).
        var run: UInt8 = 0
        var darkest: UInt8 = 255
        /// The page's structure for alignment (luma, 0 = not yet): set when the reference is first confirmed (a clean
        /// reading, or decided old) and to the ink's luma when ink is captured, then left alone, so a lagging drift
        /// estimate cannot fade the page model the way the adaptive reference follows it.
        var structure: UInt8 = 0
        /// Captured as the rim of neighboring ink (rims do not grow further).
        var rim = false
    }

    public let configuration: Configuration
    /// Raster size.
    public var width: Int { configuration.rasterWidth }
    public var height: Int { configuration.rasterHeight }
    /// Captured ink opacity per page-raster pixel (0 = none), row-major.
    public var alpha: [UInt8] { inkAlpha }
    var inkAlpha: [UInt8] = []

    static let unknown = Int32.min / 2
    static let strokeRingSize = 2048

    var frameNumber: Int32 = 0
    var pixels: [PixelState] = []
    var tileVisit: [Int32] = []
    /// Page drift, page → desk raster pixels.
    var pageDrift = Vec2.zero
    /// This frame's Lucas–Kanade sums over the alignment samples (gradient outer products and gradient × residual),
    /// and how many samples they cover.
    var alignSums = (xx: 0.0, xy: 0.0, yy: 0.0, xr: 0.0, yr: 0.0)
    var alignSamples = 0
    var tileColumns = 0
    var tileRows = 0
    private var retainCursor = 0
    private var refreshCursor = 0
    private var refreshedOnce = false
    var strokeRing: [Int32] = []
    var strokeRingFrame: [Int32] = []
    private var palms: [Double] = []
    private static let palmWindow = 31
    private var lastAxis: Vec2?
    private var lastLength: Double?
    private var lastAxisFrame: Int32 = InkCapture.unknown
    private var lastVisit: (point: Vec2, frame: Int32)?
    // Per-tile scratch buffers.
    var current: [Float] = []
    var nearOccluder: [Bool] = []
    var appearance: [Float] = []
    var ratio: [Float] = []
    var minRows: [Float] = []
    var alignGradientX: [Float] = []
    var alignGradientY: [Float] = []
    var alignResidual: [Float] = []

    /// Creates an empty capture.
    public init(configuration: Configuration = Configuration()) {
        var c = configuration
        c.rasterWidth = max(c.rasterWidth, 1)
        c.rasterHeight = max(c.rasterHeight, 1)
        c.tileSize = max(c.tileSize, 8)
        c.ridgeDistance = max(c.ridgeDistance, 1)
        c.slack = max(c.slack, 0)
        c.confirmReadings = max(c.confirmReadings, 1)
        self.configuration = c
    }

    /// Forgets everything, captured ink included (e.g. after recalibration: the raster no longer matches the page).
    public mutating func reset() { self = InkCapture(configuration: configuration) }

    /// Number of captured ink pixels.
    public var inkPixelCount: Int { inkAlpha.reduce(0) { $0 + ($1 > 0 ? 1 : 0) } }

    /// Current page drift (raster pixels, page → desk raster).
    public var drift: Vec2 { pageDrift }

    /// Processes one frame; returns the tiles whose ink changed (nil when nothing changed).
    public mutating func update(_ frame: FrameInput, mapping: any DeskMapping, pen: InkCapturePen)
        -> CapturedInkUpdate?
    {
        allocateIfNeeded()
        frameNumber &+= 1
        let now = frameNumber
        let c = configuration
        let imageSize = frame.image.size
        let palm = palmSize(frame, pen: pen)
        let penHand = pen.handIndex.flatMap { $0 < frame.hands.count ? frame.hands[$0] : nil }
        let grip = penHand.flatMap { Self.gripPoint($0, imageSize: imageSize) }
        let tipPx = pen.tip.map { $0 * imageSize }
        if let tipPx, let grip, grip.distance(to: tipPx) > 1 {
            lastAxis = (grip - tipPx).normalized
            lastLength = grip.distance(to: tipPx)
            lastAxisFrame = now
        } else if tipPx != nil, let axis = pen.axis {
            lastAxis = axis.normalized
            lastLength = lastLength ?? 0.6 * palm
            lastAxisFrame = now
        }
        // Where the pen is: the tip estimate, else re-estimated from the grip and the last axis.
        var penTip = tipPx
        if penTip == nil, let grip, let axis = lastAxis, let length = lastLength,
            now - lastAxisFrame <= Int32(c.tipMemoryFrames)
        {
            penTip = grip - axis * length
        }
        let occluders = Occluders(
            frame, palm: palm, penTip: penTip, grip: grip, axis: lastAxis, length: lastLength, configuration: c)
        let scale = rasterScale(at: penTip ?? imageSize / 2, mapping: mapping, imageSize: imageSize)
        // The pen's position on the page (desk raster minus the drift of the tile under it).
        let penPage = penTip.map { tip -> Vec2 in
            let p = rasterPoint(tip, mapping: mapping, imageSize: imageSize)
            return p - pageDrift
        }

        // Visits.
        if pen.down || pen.probability >= c.lenientProbability, let p = penPage {
            let r = max(c.visitRadius * palm, c.minVisitRadius) * scale
            var from = p
            if let last = lastVisit, now - last.frame <= Int32(c.maxVisitGapFrames),
                last.point.distance(to: p) <= c.maxVisitJump * palm * scale
            {
                from = last.point
            }
            stampVisit(from, p, radius: r, now: now)
            lastVisit = (p, now)
            let slot = Int(now) % Self.strokeRingSize
            strokeRing[slot] = Int32(pen.strokeOrdinal ?? -1)
            strokeRingFrame[slot] = now
        }

        // Tiles: around the pen, then retained, then page refresh.
        let tileCount = tileColumns * tileRows
        var chosen = [Bool](repeating: false, count: tileCount)
        var near: [Int] = []
        var order: [Int] = []
        if let p = penPage {
            // Tiles touching the visit corridor around the pen.
            let r = max(c.visitRadius * palm, c.minVisitRadius) * scale
            let t = Double(c.tileSize)
            let c0 = max(Int(((p.x - r) / t).rounded(.down)), 0)
            let c1 = min(Int(((p.x + r) / t).rounded(.down)), tileColumns - 1)
            let r0 = max(Int(((p.y - r) / t).rounded(.down)), 0)
            let r1 = min(Int(((p.y + r) / t).rounded(.down)), tileRows - 1)
            if c0 <= c1, r0 <= r1 {
                for row in r0...r1 {
                    for col in c0...c1 {
                        let lo = Vec2(Double(col) * t, Double(row) * t)
                        let nearest = Vec2(min(max(p.x, lo.x), lo.x + t), min(max(p.y, lo.y), lo.y + t))
                        guard nearest.distance(to: p) <= r else { continue }
                        chosen[row * tileColumns + col] = true
                        near.append(row * tileColumns + col)
                    }
                }
            }
        }
        var budget = c.retainedTilesPerFrame
        var scanned = 0
        while budget > 0, scanned < tileCount {
            let t = retainCursor
            retainCursor = (retainCursor + 1) % tileCount
            scanned += 1
            guard !chosen[t], now - tileVisit[t] <= Int32(c.retainFrames) else { continue }
            chosen[t] = true
            order.append(t)
            budget -= 1
        }
        var refresh = refreshedOnce ? c.refreshTilesPerFrame : c.initialRefreshTilesPerFrame
        while refresh > 0 {
            let t = refreshCursor
            refreshCursor += 1
            if refreshCursor >= tileCount {
                refreshCursor = 0
                refreshedOnce = true
            }
            refresh -= 1
            if chosen[t] { continue }
            chosen[t] = true
            order.append(t)
        }

        var tiles: [CapturedInkTile] = []
        var credits: [Int: Int] = [:]
        let confirmRadius = max(c.confirmDistance * palm, c.minConfirmDistance) * scale
        let context = TileContext(
            frame: frame, mapping: mapping, occluders: occluders, now: now, pen: penPage, confirmRadius: confirmRadius,
            nearOccluders: occluders.grown(by: c.alignClearance * palm))
        alignSums = (0, 0, 0, 0, 0)
        alignSamples = 0
        for t in near + order where processTile(t, context, credits: &credits) { tiles.append(tileContents(t)) }
        updateDrift()
        guard !tiles.isEmpty || !credits.isEmpty else { return nil }
        return CapturedInkUpdate(
            rasterWidth: c.rasterWidth, rasterHeight: c.rasterHeight, tiles: tiles, strokeCredits: credits)
    }

    // MARK: - Setup

    private mutating func allocateIfNeeded() {
        guard pixels.isEmpty else { return }
        let c = configuration
        let n = c.rasterWidth * c.rasterHeight
        pixels = [PixelState](repeating: PixelState(), count: n)
        inkAlpha = [UInt8](repeating: 0, count: n)
        tileColumns = (c.rasterWidth + c.tileSize - 1) / c.tileSize
        tileRows = (c.rasterHeight + c.tileSize - 1) / c.tileSize
        let tiles = tileColumns * tileRows
        tileVisit = [Int32](repeating: Self.unknown, count: tiles)
        strokeRing = [Int32](repeating: -1, count: Self.strokeRingSize)
        strokeRingFrame = [Int32](repeating: Self.unknown, count: Self.strokeRingSize)
        let side = c.tileSize + 2 * (c.ridgeDistance + c.slack)
        current = [Float](repeating: 0, count: side * side)
        nearOccluder = [Bool](repeating: false, count: side * side)
        appearance = [Float](repeating: 0, count: side * side)
        ratio = [Float](repeating: 0, count: side * side)
        minRows = [Float](repeating: 0, count: side * side)
        alignGradientX.reserveCapacity(c.tileSize * c.tileSize)
        alignGradientY.reserveCapacity(c.tileSize * c.tileSize)
        alignResidual.reserveCapacity(c.tileSize * c.tileSize)
    }

    /// Median of the pen hand's (else any hand's) palm size over the last `palmWindow` measurements (Vision's palm
    /// is noisy), else a sixth of the frame width; image pixels.
    private mutating func palmSize(_ frame: FrameInput, pen: InkCapturePen) -> Double {
        let size = frame.image.size
        var palm: Double?
        if let i = pen.handIndex, i < frame.hands.count { palm = HandMetrics.palmSize(frame.hands[i], imageSize: size) }
        if palm == nil { palm = frame.hands.lazy.compactMap { HandMetrics.palmSize($0, imageSize: size) }.first }
        if let palm {
            palms.append(palm)
            if palms.count > Self.palmWindow { palms.removeFirst(palms.count - Self.palmWindow) }
        }
        guard !palms.isEmpty else { return 0.16 * size.x }
        return palms.sorted()[palms.count / 2]
    }

    /// Thumb-tip/index-tip midpoint (else either), pixel space.
    static func gripPoint(_ hand: HandObservation, imageSize: Vec2) -> Vec2? {
        let pts = [hand.point(.thumbTip), hand.point(.indexTip)].compactMap { $0 }
        guard !pts.isEmpty else { return nil }
        return pts.reduce(Vec2.zero, +) / Double(pts.count) * imageSize
    }

    // MARK: - Geometry

    /// Image pixel → desk raster pixel.
    private func rasterPoint(_ px: Vec2, mapping: any DeskMapping, imageSize: Vec2) -> Vec2 {
        let d = mapping.deskPoint(fromImage: px / imageSize)
        return Vec2(d.x * Double(configuration.rasterWidth), d.y * Double(configuration.rasterHeight))
    }

    /// Raster pixels per image pixel around `px` (mean of the two axes).
    private func rasterScale(at px: Vec2, mapping: any DeskMapping, imageSize: Vec2) -> Double {
        let a = rasterPoint(px, mapping: mapping, imageSize: imageSize)
        let bx = rasterPoint(px + Vec2(8, 0), mapping: mapping, imageSize: imageSize)
        let by = rasterPoint(px + Vec2(0, 8), mapping: mapping, imageSize: imageSize)
        let s = (a.distance(to: bx) + a.distance(to: by)) / 16
        return s.isFinite && s > 1e-6 ? s : 1
    }

    /// Moves the page drift by `driftGain` × this frame's Lucas–Kanade step δ = −A⁻¹ b, restricted to the directions
    /// the samples constrain (eigenvalues of A of at least `minAlignEigen` per sample: rules only fix the vertical)
    /// and clamped to a pixel. Takes effect from the next frame.
    private mutating func updateDrift() {
        let c = configuration
        guard c.driftGain > 0, alignSamples >= max(c.minAlignSamples, 1) else { return }
        let s = alignSums
        let n = Double(alignSamples)
        // Eigen-decomposition of the symmetric 2×2 matrix [[xx, xy], [xy, yy]].
        let trace = s.xx + s.yy
        let det = s.xx * s.yy - s.xy * s.xy
        let disc = max(trace * trace / 4 - det, 0).squareRoot()
        let l1 = trace / 2 + disc
        let l2 = trace / 2 - disc
        var v1 = Vec2(s.xy, l1 - s.xx)
        if v1.length < 1e-12 { v1 = s.xx >= s.yy ? Vec2(1, 0) : Vec2(0, 1) }
        v1 = v1.normalized
        let v2 = v1.perpendicular
        let b = Vec2(s.xr, s.yr)
        let minEigen = c.minAlignEigen * n
        var step = Vec2.zero
        if l1 >= minEigen { step -= v1 * (v1.dot(b) / l1) }
        if l2 >= minEigen { step -= v2 * (v2.dot(b) / l2) }
        let length = step.length
        if length > 1 { step /= length }
        pageDrift += step * c.driftGain
    }

    /// Tile containing raster point `p`, nil outside the raster.
    private func tileIndex(_ p: Vec2) -> Int? {
        guard p.x.isFinite, p.y.isFinite, p.x >= 0, p.y >= 0 else { return nil }
        let col = Int(p.x) / configuration.tileSize
        let row = Int(p.y) / configuration.tileSize
        guard col < tileColumns, row < tileRows else { return nil }
        return row * tileColumns + col
    }

    /// Stamps the visit corridor (capsule `a`–`b`, page raster pixels) with `now`.
    private mutating func stampVisit(_ a: Vec2, _ b: Vec2, radius r: Double, now: Int32) {
        let w = configuration.rasterWidth
        let h = configuration.rasterHeight
        guard a.x.isFinite, a.y.isFinite, b.x.isFinite, b.y.isFinite else { return }
        let x0 = max(Int((min(a.x, b.x) - r).rounded(.down)), 0)
        let x1 = min(Int((max(a.x, b.x) + r).rounded(.up)), w - 1)
        let y0 = max(Int((min(a.y, b.y) - r).rounded(.down)), 0)
        let y1 = min(Int((max(a.y, b.y) + r).rounded(.up)), h - 1)
        guard x0 <= x1, y0 <= y1 else { return }
        let ab = b - a
        let l2 = ab.lengthSquared
        let r2 = r * r
        pixels.withUnsafeMutableBufferPointer { px in
            for y in y0...y1 {
                for x in x0...x1 {
                    let p = Vec2(Double(x) + 0.5, Double(y) + 0.5)
                    let t = l2 > 1e-12 ? min(max((p - a).dot(ab) / l2, 0), 1) : 0
                    guard (p - (a + ab * t)).lengthSquared <= r2 else { continue }
                    px[y * w + x].visit = now
                }
            }
        }
        let size = configuration.tileSize
        for row in (y0 / size)...(y1 / size) {
            for col in (x0 / size)...(x1 / size) { tileVisit[row * tileColumns + col] = now }
        }
    }

    /// The tile's captured ink.
    private func tileContents(_ t: Int) -> CapturedInkTile {
        let size = configuration.tileSize
        let w = configuration.rasterWidth
        let x0 = (t % tileColumns) * size
        let y0 = (t / tileColumns) * size
        let tw = min(size, w - x0)
        let th = min(size, configuration.rasterHeight - y0)
        var out = [UInt8](repeating: 0, count: tw * th)
        for j in 0..<th {
            for i in 0..<tw { out[j * tw + i] = inkAlpha[(y0 + j) * w + x0 + i] }
        }
        return CapturedInkTile(x: x0, y: y0, width: tw, height: th, alpha: out)
    }

    /// Opacity of captured ink from the darkest ratio it showed (8-bit).
    static func opacity(_ level: UInt8) -> UInt8 {
        let q = Double(level) / 255
        let a = min(max((1 - q) / 0.55, 0.2), 1)
        return UInt8((a * 255).rounded())
    }

}
