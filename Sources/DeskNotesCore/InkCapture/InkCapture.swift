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
    /// `tip` is not image evidence (held over from an earlier frame or extrapolated from the hand): ink capture
    /// treats the tip as missing and re-estimates it from the grip.
    public var estimated: Bool

    /// Creates a pen reading.
    public init(
        tip: Vec2?, axis: Vec2? = nil, handIndex: Int? = nil, down: Bool, probability: Double = 0,
        strokeOrdinal: Int? = nil, estimated: Bool = false
    ) {
        self.tip = tip
        self.axis = axis
        self.handIndex = handIndex
        self.down = down
        self.probability = probability
        self.strokeOrdinal = strokeOrdinal
        self.estimated = estimated
    }
}

/// Ink capture: the fresh ink the camera sees on the paper, as a desk-space raster.
///
/// The tracked stroke is too coarse for small handwriting, but the pen leaves real ink. Ink capture keeps a raster
/// (`rasterWidth × rasterHeight` over desk space [0, 1]²) in *page coordinates*: desk space as the page lay when it was
/// first seen. The page slides, gets knocked, bends and turns a little under the hand, so it is registered on every
/// frame before its tiles are judged (see `align`): the page's frozen structure (rules, margin, holes, old and captured
/// ink) is matched with the frame on log luma (shadows and exposure scale luma, so they cancel), away from hands, the
/// pen and the fresh ink around it. Smoothed Lucas–Kanade steps follow slow creep (a sub-pixel page *drift*); a coarse
/// search finds knocks of up to ±`alignSearch` pixels, applied once several frames agree on one unique target in a
/// basin of its own; a frame whose own fine step is long (the page rocking, or a slide the drift lags) is judged on
/// that step when the left and right halves of the page agree on it, else each half on its own step when they are close
/// (the page bends). When registration is uncertain — a knock not yet confirmed, a sudden mismatch off any basin,
/// halves far apart — the frame is not judged: a skipped frame is cheap, false ink is permanent. Per page pixel:
/// - a *reference* of the page (luma) as last seen, refreshed wherever the pixel is visible: it brightens on any
///   reading (something dark moved off) but darkens only on clean ones, so faint, blurred or half-covered ink never
///   fades into it;
/// - the last frame it was seen *clean*: blank paper or a faint rule, i.e. no thin dark line in the ratio image *and*
///   none in the frame (so old ink is never clean, even when a half-covered first look made it the reference), and
///   not much brighter than the darkest reference nearby (so neither is the edge of an old line seen a pixel off);
/// - the last frame the pen *visited* it: was within `visitRadius` of the tip track (the tip estimate, else — tip
///   missing, held or extrapolated — the grip and the last seen pen axis) — by default at any contact probability
///   (`lenientProbability`): pen-down detection is too unreliable to gate on, while ink appearing where the pen never
///   was is never writing. The corridor is narrow while tips are seen and widens with the time since the last seen
///   tip (`maxSpread`, with the nib and pen exclusions and the confirmation distance), as the estimate drifts.
///
/// Each frame, pixels are judged on the ratio image *q* = current / darkest reference within `slack` pixels. New ink is
/// a thin dark line in *q* (a ridge of contrast ≥ `minRidge`, at most `newRatio` of the reference), or the blurred
/// rim of captured ink (at most `rimRatio`, next to it): printed rules, margins, holes and old writing cancel out in
/// *q*, and hand and pen shadows are broad, so they do not form ridges. Pixels covered by a hand (grown hull of its
/// joints), the pen (a capsule from the tip to past the grip) or the nib (a disc around the tip) are not judged, nor
/// are pixels whose ridge test would read a covered side.
///
/// A pixel showing new ink on `confirmReadings` readings at least `confirmDistance` from the pen (near it the nib, its
/// cone and its shadow's apex are thin dark lines too), without a clean reading or two other readings in a row in
/// between, is *decided*: when the pen visited it after (or at most `visitGraceFrames` before) its last clean reading,
/// and it first showed dark within `maxInkDelayReadings` judged readings after that visit (a line that appears only
/// after the pixel was read quiet several times since the pen left is the page seen misaligned, not writing; frames it
/// is hidden or not judged do not count), it is captured —
/// and stays: ink never disappears; its opacity comes from how dark it got. Otherwise, once `visitWaitFrames` pass
/// without such a visit, the dark line is old (a mark uncovered after being hidden since before the pen came, a
/// never-seen page) and goes into the reference.
///
/// Work is per square tile (`tileSize` raster pixels): every frame, the tiles touching the visit corridor around the
/// pen; a budget of tiles the pen visited recently (`retainFrames`), round-robin, so ink revealed when the hand moves
/// off is found; and a budget of tiles over the whole page, round-robin, to keep the reference fresh. Tiles with
/// undecided new ink on blank page are also read every few frames (`pendingInterval`): readings near the pen do not
/// count, so without them fresh ink would wait for the round-robin and a stray clean
/// reading in between would undo it. Those extra readings only advance new ink on blank page (no dark reference
/// structure nearby) and end runs; they leave clean times, the reference and the alignment structure alone. Storage
/// (about 24 bytes per raster pixel) is allocated once; per frame only those tiles are sampled (bilinear, through the
/// desk mapping). Pure and deterministic.
public struct InkCapture: Sendable {
    /// Tunables. Distances marked "× palm" scale with the pen hand's palm size (image pixels); raster distances are
    /// page-raster pixels.
    public struct Configuration: Sendable, Equatable {
        /// Page raster size (desk space [0, 1]² spans it); with `aspectFromMapping` the height follows the calibrated
        /// region's pixel aspect instead, so raster pixels are square on the page.
        public var rasterWidth = 1024
        public var rasterHeight = 768
        public var aspectFromMapping = true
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
        /// ... and at most this ratio (no dark reference structure within the slack).
        public var cleanMaxRatio: Float = 1.15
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
        /// ... and new ink must first show at most this many of the pixel's judged readings after the visit (frames
        /// the pixel is hidden or not judged do not count).
        public var maxInkDelayReadings = 8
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
        /// A missing (or estimated) tip is re-estimated from the grip and the last seen pen axis for this many frames.
        public var tipMemoryFrames = 150
        /// Without a seen tip, the visit corridor, the nib and pen exclusions and the confirmation distance widen
        /// linearly to `maxSpread` times their size over `spreadFrames` frames (the estimate drifts off the pen).
        public var maxSpread = 2.0
        public var spreadFrames = 30
        /// Page registration (`alignSearch` 0 disables it), on every frame before its tiles are judged (see `align`):
        /// `alignIterations` Lucas–Kanade steps, and on a sudden mismatch a search within ±`alignSearch` raster pixels
        /// (steps of 4, then 2 and 1 around several of the cheapest), whose shifts of at least 2 pixels and at least
        /// `alignHysteresis` (relative) and `minJumpGain` per point cheaper than the fine step's cost are jump
        /// candidates. A direction counts with an eigenvalue of at least `minAlignEigen` per point; frames with fewer
        /// than `minAlignPoints` points keep the drift.
        public var alignSearch = 20
        public var alignHysteresis: Float = 0.25
        /// ... and at least this much cheaper per alignment point.
        public var minJumpGain: Float = 0.0005
        public var alignIterations = 3
        /// Fraction of the refined shift applied when there was no jump (smooths fine-tracking noise).
        public var fineGain = 0.15
        public var minAlignEigen = 0.0002
        public var minAlignPoints = 60
        public var maxAlignPoints = 400
        /// Alignment points need a structure gradient of at least this (log luma per pixel: rules count).
        public var minAlignGradient: Float = 0.01
        /// When a jump is applied, or the drift moves more than `settleStep` raster pixels in a frame, new-ink readings
        /// are not counted (nor pixels decided) on that frame and the next `settleFrames` (the frame and the page may
        /// be misaligned); nor on a frame whose registration is uncertain (see `align`).
        public var settleStep = 0.5
        public var settleFrames = 3
        /// Frame samples within this (× palm) of a hand or the pen are not used for alignment.
        public var alignClearance = 0.15
        /// Tiles the pen visited within this many frames stay in the round-robin.
        public var retainFrames = 450
        /// Tile budgets per frame: retained tiles, page refresh tiles (more until the page has been seen once).
        public var retainedTilesPerFrame = 10
        public var refreshTilesPerFrame = 4
        public var initialRefreshTilesPerFrame = 96
        /// Tiles that showed new ink on an undecided pixel within `pendingFrames` are read again every
        /// `pendingInterval` frames (at most `pendingTilesPerFrame` of them per frame), so fresh ink is confirmed soon
        /// after the pen leaves it, while the readings still span a few frames.
        public var pendingFrames = 45
        public var pendingTilesPerFrame = 16
        public var pendingInterval = 3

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
        /// Judged readings without new ink since the pen's last visit, and their count when the current dark spell
        /// began (see `maxInkDelayReadings`).
        var quiet: UInt8 = 0
        var late: UInt8 = 0
        /// Readings neither new nor clean in a row within the current run.
        var misses: UInt8 = 0
    }

    public let configuration: Configuration
    /// Raster size.
    public var width: Int { rasterW }
    public var height: Int { rasterH }
    /// Raster size in use: `rasterWidth` wide, and `rasterHeight` tall or, with `aspectFromMapping`, as tall as the
    /// calibrated region's pixel aspect makes square raster pixels (fixed on the first frame).
    var rasterW = 0
    var rasterH = 0
    /// Captured ink opacity per page-raster pixel (0 = none), row-major.
    public var alpha: [UInt8] { inkAlpha }
    var inkAlpha: [UInt8] = []

    static let unknown = Int32.min / 2
    static let strokeRingSize = 2048

    var frameNumber: Int32 = 0
    var pixels: [PixelState] = []
    var tileVisit: [Int32] = []
    /// Last frame each tile showed new ink on an undecided pixel.
    var tilePending: [Int32] = []
    /// Last frame each tile was read as a pending tile.
    var tilePendingRead: [Int32] = []
    private var pendingCursor = 0
    /// Page drift, page → desk raster pixels.
    var pageDrift = Vec2.zero
    /// This frame's own fine step, when it is used instead of the smoothed drift, whether it is sure, and the drift it
    /// was measured from (see `align`).
    var frameShift = Vec2.zero
    var frameSure = true
    var priorDrift = Vec2.zero
    /// The two halves' own steps (left and right of page raster x `splitX`) for a frame whose step is not sure, when
    /// usable (`halves`).
    var halves = false
    var splitX = 0.0
    var halfLeft = Vec2.zero
    var halfRight = Vec2.zero
    /// Recent frames' cost curvature excess (see `basinShare`).
    var recentCurvature: [Double] = []
    /// A doubt about the registration (see `align`): the cost level from before it, whether a frame supported it,
    /// in-basin time seen since, the two halves' cost at their own steps, and which registrations fit this frame.
    var doubtLevel: Float?
    var doubtSupported = false
    var calmTime = 0.0
    var halvesCost: Float = .infinity
    var doubting = false
    var smoothFits = true
    var ownFits = true
    var halvesFit = true
    /// Recent alignment cost per point of the best alignment found (see `align`).
    var stillLevel: Float = 0.001
    /// The last aligned frame's timestamp, its step from the one before (see `referenceStep`) and the sum of the steps.
    var alignTime: Double?
    var frameStep = 1.0 / 30
    var alignClock = 0.0
    /// Time since a frame last had enough points to check the registration (see `maxCarry`).
    var carriedTime = 0.0
    /// Time since a frame was last judged (see `maxUnjudged`).
    var unjudgedTime = 0.0
    /// The recent cost level from before a mismatch was accepted as the norm (see `maxUnjudged`).
    var acceptedLevel: Float?
    /// The first of this frame's blocks that anchor tiles gave (see `anchorTiles`), and its points off captured ink.
    var firstAnchorBlock = Int.max
    var structurePoints = 0
    /// What each tile's structure said about x when it was last gathered (see `anchorTiles`).
    var tileXEvidence: [Float] = []
    /// Whether this frame dropped a candidate flat along x (see `jumpVotes`).
    var flatDropped = false
    /// Recent frames' jump candidates.
    var recentJumps: [JumpCandidate] = []
    /// Readings do not count toward new ink until after this frame (the page just moved).
    var unsettledUntil = InkCapture.unknown
    /// Alignment points of the current frame (structure-of-arrays scratch).
    var alignPoints = AlignPoints()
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
    private var lastSeenTipFrame: Int32 = InkCapture.unknown
    private var lastVisit: (point: Vec2, frame: Int32)?
    // Per-tile scratch buffers.
    var current: [Float] = []
    var ratio: [Float] = []
    var minRows: [Float] = []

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
        allocateIfNeeded(mapping: mapping, imageSize: frame.image.size)
        frameNumber &+= 1
        let now = frameNumber
        let c = configuration
        let imageSize = frame.image.size
        let palm = palmSize(frame, pen: pen)
        let penHand = pen.handIndex.flatMap { $0 < frame.hands.count ? frame.hands[$0] : nil }
        let grip = penHand.flatMap { Self.gripPoint($0, imageSize: imageSize) }
        let estimate = penEstimate(pen, grip: grip, palm: palm, imageSize: imageSize, now: now)
        let penTip = estimate.tip
        let spread = estimate.spread
        let occluders = Occluders(
            frame, palm: palm, penTip: penTip, grip: grip, axis: lastAxis, length: lastLength, spread: spread,
            configuration: c)
        let scale = rasterScale(at: penTip ?? imageSize / 2, mapping: mapping, imageSize: imageSize)
        let penDesk = penTip.map { rasterPoint($0, mapping: mapping, imageSize: imageSize) }
        let confirmRadius = max(c.confirmDistance * spread * palm, c.minConfirmDistance) * scale
        let visitRadius = max(c.visitRadius * spread * palm, c.minVisitRadius) * scale

        // Tiles (chosen around the pen on the page as of the last frame), then this frame's page registration.
        let tilesToProcess = chooseTiles(pen: penDesk.map { $0 - pageDrift }, radius: visitRadius, now: now)
        let alignment = align(
            tiles: tilesToProcess, frame: frame, mapping: mapping,
            nearOccluders: occluders.grown(by: c.alignClearance * palm), pen: penDesk.map { $0 - pageDrift },
            freshRadius: confirmRadius)
        unjudgedTime = alignment.judge && registrationFits ? 0 : unjudgedTime + frameStep
        if alignment.settle { unsettledUntil = now + Int32(c.settleFrames) }
        // The pen's position on the page.
        let penPage = penDesk.map { $0 - pageDrift }

        // Visits.
        if pen.down || pen.probability >= c.lenientProbability, let p = penPage {
            let r = visitRadius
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

        var tiles: [CapturedInkTile] = []
        var credits: [Int: Int] = [:]
        let context = TileContext(
            frame: frame, mapping: mapping, occluders: occluders, now: now, pen: penPage, confirmRadius: confirmRadius,
            judging: now > unsettledUntil && alignment.judge)
        let pending = pendingTiles(excluding: tilesToProcess, now: now)
        for t in tilesToProcess {
            let r = tileRegistration(t)
            if processTile(t, context, drift: r.drift, judge: r.judge, credits: &credits) {
                tiles.append(tileContents(t))
            }
        }
        var pendingContext = context
        pendingContext.extraReading = true
        for t in pending {
            let r = tileRegistration(t)
            if processTile(t, pendingContext, drift: r.drift, judge: r.judge, credits: &credits) {
                tiles.append(tileContents(t))
            }
        }
        guard !tiles.isEmpty || !credits.isEmpty else { return nil }
        return CapturedInkUpdate(
            rasterWidth: rasterW, rasterHeight: rasterH, tiles: tiles, strokeCredits: credits)
    }

    // MARK: - Setup

    private mutating func allocateIfNeeded(mapping: any DeskMapping, imageSize: Vec2) {
        guard pixels.isEmpty else { return }
        let c = configuration
        rasterW = c.rasterWidth
        rasterH = c.rasterHeight
        if c.aspectFromMapping {
            let corners = [Vec2(0, 0), Vec2(1, 0), Vec2(1, 1), Vec2(0, 1)].map {
                mapping.imagePoint(fromDesk: $0) * imageSize
            }
            let wide = (corners[0].distance(to: corners[1]) + corners[3].distance(to: corners[2])) / 2
            let tall = (corners[0].distance(to: corners[3]) + corners[1].distance(to: corners[2])) / 2
            if wide > 1, tall > 1, wide.isFinite, tall.isFinite {
                let derived = Int((Double(rasterW) * tall / wide).rounded())
                rasterH = min(max(derived, 16), 4 * rasterW)
            }
        }
        let n = rasterW * rasterH
        pixels = [PixelState](repeating: PixelState(), count: n)
        inkAlpha = [UInt8](repeating: 0, count: n)
        tileColumns = (rasterW + c.tileSize - 1) / c.tileSize
        tileRows = (rasterH + c.tileSize - 1) / c.tileSize
        let tiles = tileColumns * tileRows
        tileVisit = [Int32](repeating: Self.unknown, count: tiles)
        tilePending = [Int32](repeating: Self.unknown, count: tiles)
        tilePendingRead = [Int32](repeating: Self.unknown, count: tiles)
        tileXEvidence = [Float](repeating: 0, count: tiles)
        strokeRing = [Int32](repeating: -1, count: Self.strokeRingSize)
        strokeRingFrame = [Int32](repeating: Self.unknown, count: Self.strokeRingSize)
        let side = c.tileSize + 2 * (c.ridgeDistance + c.slack)
        current = [Float](repeating: 0, count: side * side)
        ratio = [Float](repeating: 0, count: side * side)
        minRows = [Float](repeating: 0, count: side * side)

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

    /// Where the pen tip is (pixel space) and how uncertain that is. A tip from image evidence is taken as is (and
    /// refreshes the pen axis); a missing or estimated one (`InkCapturePen.estimated`: held or extrapolated by the
    /// tracker) is re-estimated from the grip and the last seen axis for up to `tipMemoryFrames`, else the tracker's
    /// estimate is used. `spread` (1 for a seen tip) grows linearly to `maxSpread` over `spreadFrames` frames since the
    /// last seen tip: it scales the visit corridor, the nib and pen exclusions and the confirmation distance.
    private mutating func penEstimate(_ pen: InkCapturePen, grip: Vec2?, palm: Double, imageSize: Vec2, now: Int32)
        -> (tip: Vec2?, spread: Double)
    {
        let c = configuration
        let tipPx = pen.tip.map { $0 * imageSize }
        if let tipPx, !pen.estimated {
            if let grip, grip.distance(to: tipPx) > 1 {
                lastAxis = (grip - tipPx).normalized
                lastLength = grip.distance(to: tipPx)
                lastAxisFrame = now
            } else if let axis = pen.axis {
                lastAxis = axis.normalized
                lastLength = lastLength ?? 0.6 * palm
                lastAxisFrame = now
            }
            lastSeenTipFrame = now
            return (tipPx, 1)
        }
        // Short gaps are bridged by joined visits (`maxVisitGapFrames`); past them the corridor widens.
        let since = Double(now - lastSeenTipFrame - Int32(c.maxVisitGapFrames))
        let grow = min(max(since / Double(max(c.spreadFrames, 1)), 0), 1)
        let spread = 1 + (max(c.maxSpread, 1) - 1) * grow
        if let grip, let axis = lastAxis, let length = lastLength, now - lastAxisFrame <= Int32(c.tipMemoryFrames) {
            return (grip - axis * length, spread)
        }
        return (tipPx, spread)
    }

    // MARK: - Geometry

    /// Image pixel → desk raster pixel.
    private func rasterPoint(_ px: Vec2, mapping: any DeskMapping, imageSize: Vec2) -> Vec2 {
        let d = mapping.deskPoint(fromImage: px / imageSize)
        return Vec2(d.x * Double(rasterW), d.y * Double(rasterH))
    }

    /// Raster pixels per image pixel around `px` (mean of the two axes).
    private func rasterScale(at px: Vec2, mapping: any DeskMapping, imageSize: Vec2) -> Double {
        let a = rasterPoint(px, mapping: mapping, imageSize: imageSize)
        let bx = rasterPoint(px + Vec2(8, 0), mapping: mapping, imageSize: imageSize)
        let by = rasterPoint(px + Vec2(0, 8), mapping: mapping, imageSize: imageSize)
        let s = (a.distance(to: bx) + a.distance(to: by)) / 16
        return s.isFinite && s > 1e-6 ? s : 1
    }

    /// This frame's tiles: those touching the visit corridor around `pen` (page raster), then a budget of recently
    /// visited ones, then a budget of page-refresh ones (both round-robin).
    private mutating func chooseTiles(pen: Vec2?, radius r: Double, now: Int32) -> [Int] {
        let c = configuration
        let tileCount = tileColumns * tileRows
        var chosen = [Bool](repeating: false, count: tileCount)
        var near: [Int] = []
        var order: [Int] = []
        if let p = pen {
            // Tiles touching the visit corridor around the pen.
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

        return near + order
    }

    /// Tiles (not in `excluding`) that showed new ink on undecided pixels within `pendingFrames` and were not read as
    /// pending within `pendingInterval` frames, up to `pendingTilesPerFrame` of them (round-robin).
    private mutating func pendingTiles(excluding: [Int], now: Int32) -> [Int] {
        let c = configuration
        let count = tilePending.count
        guard c.pendingTilesPerFrame > 0, count > 0 else { return [] }
        let taken = Set(excluding)
        var out: [Int] = []
        var scanned = 0
        while out.count < c.pendingTilesPerFrame, scanned < count {
            let t = pendingCursor
            pendingCursor = (pendingCursor + 1) % count
            scanned += 1
            guard now - tilePending[t] <= Int32(c.pendingFrames), now - tilePendingRead[t] >= Int32(c.pendingInterval),
                !taken.contains(t)
            else { continue }
            tilePendingRead[t] = now
            out.append(t)
        }
        return out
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
        let w = rasterW
        let h = rasterH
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
                    px[y * w + x].quiet = 0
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
        let w = rasterW
        let x0 = (t % tileColumns) * size
        let y0 = (t / tileColumns) * size
        let tw = min(size, w - x0)
        let th = min(size, rasterH - y0)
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
