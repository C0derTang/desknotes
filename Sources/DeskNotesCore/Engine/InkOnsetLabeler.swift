import Foundation

/// Ground truth derived from ink onset: pen-down intervals (in the recording's own timestamps, seconds) and tip
/// positions (image space). JSON: `{"intervals": [{"start": t0, "end": t1}], "tips": [{"t": t, "x": nx, "y": ny}]}`.
///
/// Time convention. Each ink pixel's onset is the frame its ink was laid: the frame it first read as ink, or, when the
/// nib, pen body or shadow hid it until later, the nib's last ink-like reading inside that hidden gap.
/// - interval start = the first frame with new ink, shifted back `round(revealLagFrames)` = 1 frame (estimated
///   touch time);
/// - interval end = the last frame with new ink (not shifted);
/// - tips = centroids of the ink first seen clean in each frame (ink hidden for longer than `maxTipRevealFrames`
///   after its onset is left out), dated half a frame plus `revealLagFrames` (1.2 frames in all) before that frame
///   (fresh ink is first seen 0–2 frames after the nib passed), interpolated onto frame times.
/// Transitions are therefore uncertain by about a frame: score contact with `ReplayMetrics.toleranceConfusion`.
/// `tips` may be absent in the JSON (decodes as empty).
public struct InkOnsetLabels: Sendable, Codable, Equatable {
    /// One pen-down interval, inclusive on both ends.
    public struct Interval: Sendable, Codable, Equatable {
        public var start: Double
        public var end: Double

        /// Creates an interval.
        public init(start: Double, end: Double) {
            self.start = start
            self.end = end
        }
    }

    /// The labeled tip at one frame (image space).
    public struct Tip: Sendable, Codable, Equatable {
        public var t: Double
        public var x: Double
        public var y: Double

        /// Creates a tip label.
        public init(t: Double, x: Double, y: Double) {
            self.t = t
            self.x = x
            self.y = y
        }
    }

    public var intervals: [Interval]
    public var tips: [Tip]

    /// Creates a label set.
    public init(intervals: [Interval] = [], tips: [Tip] = []) {
        self.intervals = intervals
        self.tips = tips
    }

    private enum CodingKeys: String, CodingKey { case intervals, tips }

    /// Decodes labels; `tips` is optional.
    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        intervals = try c.decode([Interval].self, forKey: .intervals)
        tips = try c.decodeIfPresent([Tip].self, forKey: .tips) ?? []
    }
}

/// One reference ink pixel and the frame its ink was laid (kept onsets only).
public struct InkPixelOnset: Sendable, Equatable {
    public var x: Int
    public var y: Int
    /// Frame index (order of `InkOnsetLabeler.observe`) of the ink onset.
    public var frame: Int
    /// Frame the ink was first seen clean (≥ `frame`); -1 when it was hidden for longer than `maxOnsetGapFrames`.
    public var seen: Int
}

/// Everything the labeler derived, per frame and per ink pixel.
public struct InkOnsetResult: Sendable {
    /// Timestamps of the observed frames, in order.
    public var timestamps: [Double]
    /// Per frame: labeled pen-down.
    public var down: [Bool]
    /// Per frame: labeled tip in pixel space (nil when up or when no new ink appeared that frame).
    public var tips: [Vec2?]
    /// Per frame: number of ink pixels whose onset is that frame.
    public var newInk: [Int]
    /// Ink pixels with a reliable onset.
    public var onsets: [InkPixelOnset]
    /// Number of candidate ink pixels found in the reference.
    public var inkPixelCount: Int
    /// Per frame: mean estimated paper drift (pixels) of the frame relative to the reference over the alignment
    /// tiles.
    public var shifts: [Vec2]
    /// Candidate pixels dropped, by reason ("preexisting", "poor_fit", "hidden_onset", "still_nib", "incoherent",
    /// "out_of_order", …).
    public var rejected: [String: Int]
    /// Labels in the JSON format (image-space tips).
    public var labels: InkOnsetLabels
}

/// Derives pen-down ground truth from ink onset in a recording.
///
/// 1. Ink mask: thin dark lines in the `reference` (all ink visible, no hand) that are absent from `blank` (before
///    any writing). Lines are found with a ridge detector (pixel darker than *both* sides at `lineDistance` px along
///    some direction, as a ratio), so soft shadows and shadow edges do not register and static notebook rules,
///    margins and holes cancel out (with `blankShiftTolerance` px of slack for paper drift).
/// 2. Paper drift: the page slides and bends under the hand, so each frame is aligned to the reference per tile
///    (integer shift maximizing the ridge response on rules, margins and ink, with hysteresis).
/// 3. Per frame (`observe`), each ink pixel reads *ink* (ridge ≥ `inkFraction` of the reference's), *not ink*
///    (ridge ≤ `notInkFraction` of it), both only in full light, or *unobserved*: skin (redder), much brighter than
///    the reference, in shade (a shadow or an opaque pen body over fresh ink looks like clean paper in shade), next to
///    something dark (nib, pen, shadow edge), or an ambiguous (blurred) reading. Unobserved readings with an ink-like
///    ridge are kept apart as *ink-like*: the nib passing over the pixel (or a thin pen cone or shadow tip).
/// 4. Onset (`finish`): a weighted step fit over the observed readings gives the frame the ink was first seen.
///    "Not ink" readings where already-inked neighbors read "not ink" (a pale pen body over ink) are discarded first.
///    When the pixel was unobserved right before that, the ink was laid in the hidden gap: the onset is back-dated to
///    the last ink-like reading in it (the nib laying the ink; the pen body and shadow then sat on it), up to
///    `maxHiddenFrames`. Pixels that were ink from the start, fit poorly, were hidden for more than
///    `maxOnsetGapFrames` with no ink-like reading, had ink-like readings spread over more than `maxStillNibFrames`
///    (a still nib hovering over the spot: the touch could be anywhere in it), whose onset no neighbor shares, or that
///    are dated well apart from most ink around them (`agreementFraction`: revealed late, not drawn then) are dropped.
/// 5. Per onset frame only the largest new-ink cluster counts. Frames with ≥ `minPixelsPerFrame` new pixels are down,
///    gaps ≤ `mergeGapFrames` merge, small intervals are dropped. Tips interpolate the track of centroids of each
///    frame's largest cluster of ink first seen clean then (dated half a frame plus `revealLagFrames` earlier), minus
///    outliers and kinks.
///
/// Pure and deterministic; memory is one byte per ink pixel per frame. Validated on paper only: on the synthetic wood
/// desk (white pen on dark wood) it gives F1 ≈ 0.8 and tip p95 ≈ 35 px.
public struct InkOnsetLabeler: Sendable {
    /// Tunables (pixel units at the analysis resolution).
    public struct Parameters: Sendable {
        /// Ridge detector half-span in pixels (lines up to ~`2 * lineDistance - 2` px wide).
        public var lineDistance = 3
        /// Minimum reference ridge contrast for an ink pixel.
        public var maskContrast = 0.2
        /// Minimum reference ridge contrast above the blank's (max over the shift tolerance).
        public var maskDifference = 0.14
        /// Paper drift between blank and reference absorbed by the mask, pixels.
        public var blankShiftTolerance = 5
        /// Residual paper drift absorbed per frame (after alignment) when testing for ink, pixels.
        public var alignTolerance = 1
        /// Per-frame paper drift search radius (integer translation vs. the reference), pixels; 0 disables.
        public var alignSearch = 6
        /// Reference structure this far around the ink (pixels) is used for alignment.
        public var alignMargin = 40
        /// Minimum reference ridge contrast of an alignment point (rules count).
        public var alignContrast = 0.06
        /// The paper bends and rotates, so drift is estimated per square tile of this size (pixels) over the ink.
        public var alignTileSize = 64
        /// Alignment points of a tile are strided down to at most this many.
        public var maxAlignPoints = 1500
        /// Tiles with fewer alignment points keep the previous shift.
        public var minAlignPoints = 40
        /// Score penalty per squared pixel of change from the previous frame's shift.
        public var alignPull = 0.0005
        /// A tile only moves off its previous shift when the score improves by at least this much (mean ridge).
        public var alignHysteresis = 0.004
        /// A frame shows ink when its ridge contrast reaches this fraction of the reference's.
        public var inkFraction = 0.5
        /// ... and at least this absolute ridge contrast.
        public var minInkContrast = 0.08
        /// A frame shows *no* ink only below this fraction of the reference's ridge contrast; readings between the
        /// two fractions (blurred or defocused ink, or the faint texture of a pen body lying on ink) are treated as
        /// unobserved.
        public var notInkFraction = 0.15
        /// Ring radius (pixels) of the occlusion test.
        public var ringRadius = 4
        /// Occluded when the ring is this much brighter than the (exposure-normalized) reference.
        public var occludeBrighter = 1.35
        /// Occluded when the ring is darker than this fraction of the reference (deeper than a shadow).
        public var occludeDarker = 0.35
        /// Unobserved when any ring sample is darker than this fraction of the ring's median (relative to the
        /// reference): a pen, nib or shadow edge right next to the pixel spoils the line test.
        public var ringUniformity = 0.5
        /// Ink readings need the ring at least this bright relative to the (exposure-normalized) reference: ink is
        /// only confirmed outside shadows, whose thin parts (the pen's cone) look like lines.
        public var inkMinRing = 0.75
        /// "Not ink" readings need the ring at least this bright too: an opaque pen body over fresh ink reads like
        /// clean paper in shade.
        public var notInkMinRing = 0.75
        /// Occluded when the ring's redness (r − b) / (r + g + b) exceeds the reference's by this (skin).
        public var occludeRedness = 0.05
        /// Largest gap (frames) between the last not-ink and first ink observation of a kept onset without an ink-like
        /// reading in the gap.
        public var maxOnsetGapFrames = 8
        /// Largest such gap (frames) when the onset is back-dated to an ink-like reading in it.
        public var maxHiddenFrames = 30
        /// Ink-like readings in a hidden gap spread over more frames than this are a still nib (hovering over the spot
        /// before the stroke, or lifting after it): the pixel is dropped.
        public var maxStillNibFrames = 5
        /// Readings of a pixel are discarded when at least `minContradictions` already-inked pixels within this
        /// radius (pixels) read "not ink" in the same frame (a pale pen body covering ink).
        public var contradictionRadius = 8
        public var minContradictions = 2
        /// Frames an onset is moved earlier when its first ink reading is not followed by another one (the pen's
        /// dark cone trailing over fresh ink, a frame after the nib passed), never before the last clean not-ink.
        public var trailingConeLeadFrames = 1
        /// Weight of "not ink" readings after the onset in the step fit (ink readings before it weigh 1).
        public var lateNotInkWeight = 0.4
        /// Largest step-fit error as a fraction of the pixel's observations.
        public var maxFitErrorFraction = 0.25
        /// Minimum ink observations after the onset.
        public var minInkObservations = 3
        /// A kept onset needs an 8-neighbor ink pixel whose onset is within this many frames.
        public var coherenceFrames = 2
        /// ... and at least `agreementFraction` of the onsets within `agreementRadius` pixels within
        /// ±`agreementFrames` of it (0 radius disables the test).
        public var agreementRadius = 4
        public var agreementFrames = 3
        public var agreementFraction = 0.25
        /// Frames with at least this many new ink pixels are pen-down.
        public var minPixelsPerFrame = 2
        /// Pen-down runs separated by at most this many frames merge.
        public var mergeGapFrames = 2
        /// Intervals with fewer new ink pixels are dropped (hover nib blobs, noise).
        public var minIntervalPixels = 12
        /// New-ink pixels of one frame within this distance (pixels) form one cluster; only the largest cluster
        /// counts (one pen draws in one place).
        public var clusterRadius = 10.0
        /// Largest plausible tip motion between consecutive frames, pixels.
        public var maxStep = 30.0
        /// Frames between drawing and the ink's first clean sighting (nib, pen body and motion blur hide it): tips
        /// (from first clean sightings) are dated this much earlier and interval starts move back by it, rounded.
        /// Calibrated on synthetic scenes.
        public var revealLagFrames = 0.7
        /// Tips only use ink first seen clean at most this many frames after its onset.
        public var maxTipRevealFrames = 2
        /// Frames with fewer new ink pixels give no tip sample (but still count as down).
        public var minTipPixels = 4
        /// A tip sample farther than this (pixels) from the line through its neighbors is dropped.
        public var maxKink = 8.0
        /// Tips with no other tip within `maxStep` pixels in ±this many frames are dropped as outliers.
        public var outlierWindow = 3

        /// Creates the default parameters.
        public init() {}
    }

    public let parameters: Parameters
    public let width: Int
    public let height: Int
    /// Candidate ink pixels (row-major order).
    public let inkX: [Int32]
    public let inkY: [Int32]
    private let refRidge: [Float]
    /// 8 per ink pixel: reference luma on the ring.
    private let refRing: [Float]
    private let refRedness: [Float]
    private let referenceLuma: LumaImage
    /// Frame region analysed per frame (ink bounding box plus alignment margins), image pixels.
    private let region: (x0: Int, y0: Int, x1: Int, y1: Int)
    /// Per alignment tile: points (region-linear index into the reference) and their reference ridge weights.
    private let alignIndex: [[Int32]]
    private let alignWeight: [[Float]]
    /// Alignment tile of each ink pixel.
    private let inkTile: [Int32]
    private var tileShifts: [SIMD2<Int>]
    private var states: [UInt8] = []
    private var timestamps: [Double] = []
    private var shifts: [Vec2] = []
    private var regionLuma: [UInt8]
    private var regionRidge: [Float]

    /// Observation codes stored per ink pixel per frame.
    static let occluded: UInt8 = 0
    static let notInk: UInt8 = 1
    static let ink: UInt8 = 2
    static let dark: UInt8 = 3
    static let nonUniform: UInt8 = 4
    /// Ink-like ridge, but in shade or next to something dark: the nib passing (or a thin pen cone / shadow tip).
    static let inkLike: UInt8 = 5
    static let ambiguous: UInt8 = 6
    static let skin: UInt8 = 7
    /// No line, but in shade (a shadow, or a pen body over fresh ink).
    static let shadedNotInk: UInt8 = 8

    /// Builds the ink mask from `reference` (all ink visible, no hand) and `blank` (no ink yet; nil when the recording
    /// has no hand-free lead-in — static lines then remain and get dropped as "ink from the start").
    public init(reference: BGRAImage, blank: BGRAImage?, parameters: Parameters = Parameters()) {
        self.parameters = parameters
        width = reference.width
        height = reference.height
        let w = width
        let h = height
        let refLuma = reference.luma()
        referenceLuma = refLuma
        let d = parameters.lineDistance
        let search = max(parameters.alignSearch, 0)
        // Every per-frame read of an ink pixel stays within `reach` of it.
        let reach = max(d + parameters.alignTolerance, parameters.ringRadius) + search + 1
        let margin = reach + parameters.blankShiftTolerance
        let refR = Self.ridgeImage(refLuma, distance: d)
        var blankMax = [Float](repeating: 0, count: w * h)
        if let blank, blank.width == w, blank.height == h {
            blankMax = Self.maxFilter(
                Self.ridgeImage(blank.luma(), distance: d), width: w, height: h,
                radius: parameters.blankShiftTolerance)
        }
        var xs: [Int32] = []
        var ys: [Int32] = []
        let minC = Float(parameters.maskContrast)
        let minD = Float(parameters.maskDifference)
        if w > 2 * margin, h > 2 * margin {
            for y in margin..<(h - margin) {
                for x in margin..<(w - margin) {
                    let i = y * w + x
                    if refR[i] >= minC, refR[i] - blankMax[i] >= minD {
                        xs.append(Int32(x))
                        ys.append(Int32(y))
                    }
                }
            }
        }
        inkX = xs
        inkY = ys
        var ridge: [Float] = []
        var ring: [Float] = []
        var red: [Float] = []
        ridge.reserveCapacity(xs.count)
        ring.reserveCapacity(xs.count * 8)
        red.reserveCapacity(xs.count)
        let offsets = Self.ringOffsets(radius: parameters.ringRadius)
        for k in xs.indices {
            let x = Int(xs[k])
            let y = Int(ys[k])
            ridge.append(refR[y * w + x])
            var redness: Float = 0
            for (ox, oy) in offsets {
                ring.append(Float(refLuma[x + ox, y + oy]))
                redness += Self.redness(reference, x + ox, y + oy)
            }
            red.append(redness / Float(offsets.count))
        }
        refRidge = ridge
        refRing = ring
        refRedness = red
        var box = (x0: 0, y0: 0, x1: 0, y1: 0)
        var tilePoints: [[Int32]] = []
        var tileWeights: [[Float]] = []
        var tiles: [Int32] = []
        if !xs.isEmpty {
            let pad = max(reach, parameters.alignMargin + search + d + 1)
            let minX = Int(xs.min()!)
            let minY = Int(ys.min()!)
            let maxX = Int(xs.max()!)
            let maxY = Int(ys.max()!)
            let ink = (x0: minX, y0: minY, x1: maxX + 1, y1: maxY + 1)
            box = (max(0, ink.x0 - pad), max(0, ink.y0 - pad), min(w, ink.x1 + pad), min(h, ink.y1 + pad))
            let t = max(parameters.alignTileSize, 8)
            let cols = (ink.x1 - ink.x0 + t - 1) / t
            let rows = (ink.y1 - ink.y0 + t - 1) / t
            tiles = xs.indices.map { k -> Int32 in
                let row: Int = (Int(ys[k]) - ink.y0) / t
                let col: Int = (Int(xs[k]) - ink.x0) / t
                return Int32(row * cols + col)
            }
            // Alignment points: reference structure (rules, margins, ink) within a tile (plus a quarter-tile overlap,
            // and the alignment margin for border tiles), far enough inside the region that every searched shift
            // stays on computed ridge values; strided so their number stays bounded.
            let inset = search + d + 1
            let rw = box.x1 - box.x0
            let overlap = t / 4
            for row in 0..<rows {
                for col in 0..<cols {
                    var x0 = ink.x0 + col * t - overlap
                    var y0 = ink.y0 + row * t - overlap
                    var x1 = ink.x0 + (col + 1) * t + overlap
                    var y1 = ink.y0 + (row + 1) * t + overlap
                    if col == 0 { x0 -= parameters.alignMargin }
                    if row == 0 { y0 -= parameters.alignMargin }
                    if col == cols - 1 { x1 += parameters.alignMargin }
                    if row == rows - 1 { y1 += parameters.alignMargin }
                    x0 = max(x0, box.x0 + inset)
                    y0 = max(y0, box.y0 + inset)
                    x1 = min(x1, box.x1 - inset)
                    y1 = min(y1, box.y1 - inset)
                    var candidates: [(Int32, Float)] = []
                    if x1 > x0, y1 > y0 {
                        for y in y0..<y1 {
                            for x in x0..<x1 {
                                let v = refR[y * w + x]
                                if v >= Float(parameters.alignContrast) {
                                    candidates.append((Int32((y - box.y0) * rw + x - box.x0), v))
                                }
                            }
                        }
                    }
                    let limit = max(parameters.maxAlignPoints, 1)
                    let step = max(1, (candidates.count + limit - 1) / limit)
                    let picked = Swift.stride(from: 0, to: candidates.count, by: step).map { candidates[$0] }
                    tilePoints.append(picked.map(\.0))
                    tileWeights.append(picked.map(\.1))
                }
            }
        }
        region = box
        alignIndex = tilePoints
        alignWeight = tileWeights
        inkTile = tiles
        tileShifts = [SIMD2<Int>](repeating: .zero, count: tilePoints.count)
        let area = (box.x1 - box.x0) * (box.y1 - box.y0)
        regionLuma = [UInt8](repeating: 0, count: area)
        regionRidge = [Float](repeating: 0, count: area)
    }

    /// Number of candidate ink pixels.
    public var inkPixelCount: Int { inkX.count }

    /// Records one frame (frames must be passed in order and have the reference's size).
    public mutating func observe(_ image: BGRAImage, timestamp: Double) {
        timestamps.append(timestamp)
        let n = inkX.count
        guard n > 0, image.width == width, image.height == height else {
            shifts.append(shifts.last ?? .zero)
            states.append(contentsOf: repeatElement(Self.occluded, count: n))
            return
        }
        let gain = Float(exposureGain(image))
        let rw = region.x1 - region.x0
        let rh = region.y1 - region.y0
        let p = parameters
        let d = p.lineDistance
        let ridgeOffsets = Self.ridgeOffsets(distance: d, stride: rw)
        let box = region
        image.pixels.withUnsafeBufferPointer { px in
            regionLuma.withUnsafeMutableBufferPointer { out in
                for y in box.y0..<box.y1 {
                    var j = (y - box.y0) * rw
                    var i = (y * width + box.x0) * 4
                    for _ in box.x0..<box.x1 {
                        out[j] = Self.luma(px, i)
                        j += 1
                        i += 4
                    }
                }
            }
        }
        regionLuma.withUnsafeBufferPointer { lum in
            regionRidge.withUnsafeMutableBufferPointer { out in
                guard rw > 2 * d, rh > 2 * d else { return }
                for y in d..<(rh - d) {
                    for x in d..<(rw - d) { out[y * rw + x] = Self.ridge(lum, y * rw + x, ridgeOffsets) }
                }
            }
        }
        for tile in tileShifts.indices { tileShifts[tile] = bestShift(tile: tile, rowStride: rw) }
        let meanShift = tileShifts.reduce(Vec2.zero) { $0 + Vec2(Double($1.x), Double($1.y)) }
        shifts.append(tileShifts.isEmpty ? .zero : meanShift / Double(tileShifts.count))
        let ringOffsets = Self.ringOffsets(radius: p.ringRadius)
        let a = p.alignTolerance
        let hi = Float(p.occludeBrighter)
        let lo = Float(p.occludeDarker)
        let redLimit = Float(p.occludeRedness)
        let fraction = Float(p.inkFraction)
        let minInk = Float(p.minInkContrast)
        let notFraction = Float(p.notInkFraction)
        let uniform = Float(p.ringUniformity)
        let litRing = Float(p.inkMinRing)
        let litNotInk = Float(p.notInkMinRing)
        var ratios = [Float](repeating: 0, count: ringOffsets.count)
        var row = [UInt8](repeating: Self.occluded, count: n)
        regionLuma.withUnsafeBufferPointer { lum in
            regionRidge.withUnsafeBufferPointer { rid in
                for k in 0..<n {
                    // Where this reference pixel sits in the (drifted) frame.
                    let shift = tileShifts[Int(inkTile[k])]
                    let x = Int(inkX[k]) + shift.x
                    let y = Int(inkY[k]) + shift.y
                    let lx = x - box.x0
                    let ly = y - box.y0
                    var redness: Float = 0
                    for (m, (ox, oy)) in ringOffsets.enumerated() {
                        let v = Float(lum[(ly + oy) * rw + lx + ox])
                        ratios[m] = v / max(gain * refRing[k * 8 + m], 1)
                        redness += Self.redness(image, x + ox, y + oy)
                    }
                    redness /= Float(ringOffsets.count)
                    ratios.sort()
                    let ring = 0.5 * (ratios[3] + ratios[4])
                    if redness - refRedness[k] > redLimit {
                        row[k] = Self.skin
                        continue
                    }
                    if ring > hi { continue }
                    // Something dark right next to the pixel (pen, nib, a shadow edge) spoils the line test.
                    let uniformRing = ratios[0] >= uniform * ring
                    var best: Float = 0
                    for dy in -a...a {
                        for dx in -a...a { best = max(best, rid[(ly + dy) * rw + lx + dx]) }
                    }
                    if best >= max(minInk, fraction * refRidge[k]) {
                        // Ink only counts in full light: a thin shadow (pen cone) ahead of the tip mimics a line.
                        row[k] = ring >= litRing && uniformRing ? Self.ink : Self.inkLike
                    } else if ring < lo {
                        row[k] = Self.dark
                    } else if !uniformRing {
                        row[k] = Self.nonUniform
                    } else if best <= notFraction * refRidge[k] {
                        row[k] = ring >= litNotInk ? Self.notInk : Self.shadedNotInk
                    } else {
                        row[k] = Self.ambiguous
                    }
                }
            }
        }
        states.append(contentsOf: row)
    }

    /// Integer paper drift of `tile` in the current frame (in `regionRidge`) relative to the reference: the shift
    /// maximizing the reference-weighted ridge response at the tile's alignment points, with a small pull toward the
    /// previous shift and hysteresis, so ambiguous or covered tiles (only horizontal rules, or the hand) keep it.
    private func bestShift(tile: Int, rowStride rw: Int) -> SIMD2<Int> {
        let previous = tileShifts[tile]
        let search = max(parameters.alignSearch, 0)
        let index = alignIndex[tile]
        let weight = alignWeight[tile]
        guard search > 0, index.count >= max(parameters.minAlignPoints, 1) else { return previous }
        let total = weight.reduce(0, +)
        guard total > 0 else { return previous }
        let pull = Float(parameters.alignPull)
        var best = previous
        var bestScore = -Float.infinity
        var previousScore = -Float.infinity
        regionRidge.withUnsafeBufferPointer { rid in
            for dy in -search...search {
                for dx in -search...search {
                    let offset = dy * rw + dx
                    var sum: Float = 0
                    for i in index.indices { sum += weight[i] * rid[Int(index[i]) + offset] }
                    let ex = Float(dx - previous.x)
                    let ey = Float(dy - previous.y)
                    let score = sum / total - pull * (ex * ex + ey * ey)
                    if dx == previous.x, dy == previous.y { previousScore = score }
                    if score > bestScore {
                        bestScore = score
                        best = SIMD2(dx, dy)
                    }
                }
            }
        }
        return bestScore - previousScore >= Float(parameters.alignHysteresis) ? best : previous
    }

    /// Fits onsets and groups them into pen-down intervals and tips.
    public func finish() -> InkOnsetResult {
        let p = parameters
        let n = inkX.count
        let frames = timestamps.count
        var onset = [Int](repeating: Rejection.unobserved.rawValue, count: n)
        var seen = [Int](repeating: -1, count: n)
        for k in 0..<n { onset[k] = fitOnset(pixel: k, frames: frames, states: states).onset }
        // Ink never disappears: where already-inked neighbors read "not ink", something pale (the pen body) covers
        // the spot. Treat those "not ink" readings as unobserved and fit again.
        let cleaned = maskingContradictions(onsets: onset, frames: frames)
        for k in 0..<n { (onset[k], seen[k]) = fitOnset(pixel: k, frames: frames, states: cleaned) }
        var rejected: [String: Int] = [:]
        for o in onset where o < 0 {
            rejected[Rejection(rawValue: o)?.name ?? "other", default: 0] += 1
        }
        // Spatial-temporal coherence: an onset must be shared by a neighboring ink pixel.
        let rw = region.x1 - region.x0
        let rh = region.y1 - region.y0
        var grid = [Int32](repeating: -1, count: max(rw * rh, 0))
        for k in 0..<n where onset[k] >= 0 {
            let ly: Int = Int(inkY[k]) - region.y0
            let lx: Int = Int(inkX[k]) - region.x0
            grid[ly * rw + lx] = Int32(onset[k])
        }
        var onsets: [InkPixelOnset] = []
        for k in 0..<n where onset[k] >= 0 {
            let lx = Int(inkX[k]) - region.x0
            let ly = Int(inkY[k]) - region.y0
            var supported = false
            for dy in -1...1 {
                for dx in -1...1 where dx != 0 || dy != 0 {
                    let x = lx + dx
                    let y = ly + dy
                    guard x >= 0, y >= 0, x < rw, y < rh else { continue }
                    let o = grid[y * rw + x]
                    if o >= 0, abs(Int(o) - onset[k]) <= p.coherenceFrames { supported = true }
                }
            }
            if supported {
                onsets.append(InkPixelOnset(x: Int(inkX[k]), y: Int(inkY[k]), frame: onset[k], seen: seen[k]))
            }
        }
        rejected["incoherent"] = onset.filter { $0 >= 0 }.count - onsets.count
        let ordered = onsets.count
        onsets = Self.agreeingOnsets(
            onsets, radius: p.agreementRadius, frames: p.agreementFrames, fraction: p.agreementFraction)
        rejected["out_of_order"] = ordered - onsets.count
        let coherent = onsets.count
        onsets = Self.largestClusters(onsets, radius: p.clusterRadius)
        rejected["off_cluster"] = coherent - onsets.count
        var count = [Int](repeating: 0, count: frames)
        for o in onsets { count[o.frame] += 1 }
        // Tips: per frame, the largest cluster of the ink first seen clean then (promptly after its onset).
        let promptlySeen = onsets.filter { $0.seen >= 0 && $0.seen - $0.frame <= p.maxTipRevealFrames }
        let sightings = Self.largestClusters(
            promptlySeen.map { InkPixelOnset(x: $0.x, y: $0.y, frame: $0.seen, seen: $0.seen) }, radius: p.clusterRadius
        )
        var tipCount = [Int](repeating: 0, count: frames)
        var sum = [Vec2](repeating: .zero, count: frames)
        for o in sightings {
            tipCount[o.frame] += 1
            let x: Double = Double(o.x) + 0.5
            let y: Double = Double(o.y) + 0.5
            sum[o.frame] += Vec2(x, y)
        }
        let active = count.map { $0 >= p.minPixelsPerFrame }
        var down = [Bool](repeating: false, count: frames)
        var tips = [Vec2?](repeating: nil, count: frames)
        var labels = InkOnsetLabels()
        let runs = Self.mergeRuns(ReplayMetrics.segments(active), gap: p.mergeGapFrames)
        let lag = max(p.revealLagFrames, 0)
        let shift = Int(lag.rounded())
        for run in runs {
            let pixels = (run.start..<run.end).reduce(0) { $0 + count[$1] }
            guard pixels >= p.minIntervalPixels else { continue }
            // The ink first seen clean in frame f was drawn, on average, half a frame before f and `lag` frames earlier.
            var track: [(time: Double, position: Vec2)] = []
            for f in run.start..<run.end where tipCount[f] >= p.minTipPixels {
                track.append((Double(f) - 0.5 - lag, sum[f] / Double(tipCount[f])))
            }
            // Drop jumps: a centroid farther than `maxStep` from every other one within `outlierWindow` frames (ink
            // that was hidden under the pen and revealed late, far from where the pen is by then).
            let window = Double(p.outlierWindow)
            track = track.filter { sample in
                let others = track.filter { $0.time != sample.time && abs($0.time - sample.time) <= window }
                return others.isEmpty || others.contains { $0.position.distance(to: sample.position) <= p.maxStep }
            }
            // Drop kinks: a centroid off the midpoint of its neighbors by more than `maxKink` px (ink revealed out of
            // order at crossings or after hiding under the pen).
            if track.count >= 3 {
                var kept = [track[0]]
                for i in 1..<(track.count - 1) {
                    let a = track[i - 1]
                    let b = track[i + 1]
                    let t = (track[i].time - a.time) / max(b.time - a.time, 1e-9)
                    let mid = Vec2.lerp(a.position, b.position, t)
                    if track[i].position.distance(to: mid) <= p.maxKink { kept.append(track[i]) }
                }
                kept.append(track[track.count - 1])
                track = kept
            }
            let first = max(0, run.start - shift)
            // The last new ink may be the final segment, seen a moment late: keep the run's end.
            let last = run.end - 1
            for f in first...last { down[f] = true }
            labels.intervals.append(.init(start: timestamps[first], end: timestamps[last]))
            for f in first...last {
                guard let tip = Self.trackPosition(track, at: Double(f), maxSpan: Double(p.mergeGapFrames + 1), p: p)
                else { continue }
                tips[f] = tip
                labels.tips.append(.init(t: timestamps[f], x: tip.x / Double(width), y: tip.y / Double(height)))
            }
        }
        return InkOnsetResult(
            timestamps: timestamps, down: down, tips: tips, newInk: count, onsets: onsets, inkPixelCount: n,
            shifts: shifts, rejected: rejected, labels: labels)
    }

    /// Why a candidate pixel got no onset (negative codes returned by `fitOnset`).
    enum Rejection: Int, CaseIterable {
        case unobserved = -1, neverInk = -2, preexisting = -3, poorFit = -4, hiddenOnset = -5, tooFewInk = -6
        case stillNib = -7

        var name: String {
            switch self {
            case .unobserved: "unobserved"
            case .neverInk: "never_ink"
            case .preexisting: "preexisting"
            case .poorFit: "poor_fit"
            case .hiddenOnset: "hidden_onset"
            case .tooFewInk: "too_few_ink"
            case .stillNib: "still_nib"
            }
        }
    }

    /// Step fit over pixel `k`'s observed readings: the onset (the frame the ink was laid) and the frame it was first
    /// seen clean (-1 when hidden for longer than `maxOnsetGapFrames`), or a negative `Rejection` code as the onset.
    private func fitOnset(pixel k: Int, frames: Int, states: [UInt8]) -> (onset: Int, seen: Int) {
        let n = inkX.count
        let p = parameters
        var totalNot = 0
        var observed = 0
        for f in 0..<frames {
            let s = states[f * n + k]
            if s == Self.notInk { totalNot += 1 }
            if s == Self.notInk || s == Self.ink { observed += 1 }
        }
        guard observed > 0 else { return (Rejection.unobserved.rawValue, -1) }
        // E(split) = ink observations before the split + w × not-ink observations at/after it (w < 1: a pale pen
        // body trailing over fresh ink reads "not ink" for a few frames right after the nib's dark reading); the
        // first minimum wins. A split before the first observation means ink from the start: no onset.
        let w = p.lateNotInkWeight
        var inkBefore = 0.0
        var notBefore = 0.0
        let notTotal = Double(totalNot)
        var bestError = w * notTotal
        var bestFrame = -1
        var bestPrevious = -1
        var lastObserved = -1
        for f in 0..<frames {
            let s = states[f * n + k]
            guard s == Self.notInk || s == Self.ink else { continue }
            let e = inkBefore + w * (notTotal - notBefore)
            if e < bestError - 1e-9 {
                bestError = e
                bestFrame = f
                bestPrevious = lastObserved
            }
            if s == Self.ink { inkBefore += 1 } else { notBefore += 1 }
            lastObserved = f
        }
        // Splitting after the last observation (never ink at the end) beats every onset: no onset.
        if inkBefore < bestError - 1e-9 { return (Rejection.neverInk.rawValue, -1) }
        guard bestFrame >= 0, bestPrevious >= 0 else { return (Rejection.preexisting.rawValue, -1) }
        guard bestError <= p.maxFitErrorFraction * Double(observed) else { return (Rejection.poorFit.rawValue, -1) }
        // Ink-like readings in the hidden gap before the first clean ink one: the nib passing over the spot.
        var firstLike = -1
        var lastLike = -1
        for f in (bestPrevious + 1)..<bestFrame where states[f * n + k] == Self.inkLike {
            if firstLike < 0 { firstLike = f }
            lastLike = f
        }
        let gap = bestFrame - bestPrevious
        guard gap <= (lastLike >= 0 ? p.maxHiddenFrames : p.maxOnsetGapFrames) else {
            return (Rejection.hiddenOnset.rawValue, -1)
        }
        var inkAfter = 0
        for f in bestFrame..<frames where states[f * n + k] == Self.ink { inkAfter += 1 }
        guard inkAfter >= p.minInkObservations else { return (Rejection.tooFewInk.rawValue, -1) }
        // A first ink reading followed by an unobserved frame is the pen's dark cone trailing over fresh ink (the
        // nib passed a frame earlier); a solid run of ink readings means the spot was clear right after the nib.
        var lead = 0
        if bestFrame + 1 < frames, states[(bestFrame + 1) * n + k] != Self.ink { lead += p.trailingConeLeadFrames }
        let firstSeen = max(bestPrevious + 1, bestFrame - lead)
        let seen = gap <= p.maxOnsetGapFrames ? firstSeen : -1
        guard lastLike >= 0 else { return (firstSeen, seen) }
        // The nib laid the ink at its last pass; the pen body and shadow then sat on it until the first clean
        // reading. Ink-like readings spread over many frames are a still nib: the touch could be anywhere in them.
        guard lastLike - firstLike <= p.maxStillNibFrames else { return (Rejection.stillNib.rawValue, -1) }
        return (lastLike, seen)
    }

    /// `states` with "not ink" readings set to unobserved wherever at least `minContradictions` ink pixels within
    /// `contradictionRadius` (excluding the pixel itself) read "not ink" more than a frame after their onset (ink
    /// readings stay: masking them would date the ink to its reveal).
    private func maskingContradictions(onsets: [Int], frames: Int) -> [UInt8] {
        let n = inkX.count
        let p = parameters
        guard n > 0, frames > 0 else { return states }
        let rw = region.x1 - region.x0
        let rh = region.y1 - region.y0
        var grid = [Int32](repeating: -1, count: rw * rh)
        for k in 0..<n {
            let ly: Int = Int(inkY[k]) - region.y0
            let lx: Int = Int(inkX[k]) - region.x0
            grid[ly * rw + lx] = Int32(k)
        }
        let r = max(p.contradictionRadius, 1)
        var neighbors: [[Int32]] = Array(repeating: [], count: n)
        for k in 0..<n {
            let lx = Int(inkX[k]) - region.x0
            let ly = Int(inkY[k]) - region.y0
            for dy in -r...r {
                for dx in -r...r where (dx != 0 || dy != 0) && dx * dx + dy * dy <= r * r {
                    let x = lx + dx
                    let y = ly + dy
                    guard x >= 0, y >= 0, x < rw, y < rh else { continue }
                    let j = grid[y * rw + x]
                    if j >= 0, onsets[Int(j)] >= 0 { neighbors[k].append(j) }
                }
            }
        }
        var out = states
        var contradiction = [Bool](repeating: false, count: n)
        for f in 0..<frames {
            for j in 0..<n {
                contradiction[j] = onsets[j] >= 0 && f > onsets[j] + 1 && states[f * n + j] == Self.notInk
            }
            for k in 0..<n {
                var hits = 0
                for j in neighbors[k] where contradiction[Int(j)] { hits += 1 }
                if hits >= p.minContradictions, states[f * n + k] == Self.notInk { out[f * n + k] = Self.occluded }
            }
        }
        return out
    }

    /// Exposure gain of `image` relative to the reference: the mode of luma ratios on a sparse grid.
    private func exposureGain(_ image: BGRAImage) -> Double {
        let bins = 90
        var histogram = [Int](repeating: 0, count: bins)
        let step = 16
        image.pixels.withUnsafeBufferPointer { px in
            var y = step / 2
            while y < height {
                var x = step / 2
                while x < width {
                    let r = Double(referenceLuma[x, y])
                    if r >= 16 {
                        let i = (y * width + x) * 4
                        let v = Double(Self.luma(px, i))
                        let b = Int(((v / r) - 0.2) / 0.02)
                        if b >= 0, b < bins { histogram[b] += 1 }
                    }
                    x += step
                }
                y += step
            }
        }
        var best = -1
        var bestCount = 0
        for b in 0..<bins {
            let c = histogram[max(b - 1, 0)] + histogram[b] + histogram[min(b + 1, bins - 1)]
            if c > bestCount {
                bestCount = c
                best = b
            }
        }
        return best < 0 ? 1 : 0.2 + 0.02 * (Double(best) + 0.5)
    }

    // MARK: - Image helpers

    /// Per-pixel median of same-sized frames (per channel); the first frame when there is only one.
    public static func median(_ images: [BGRAImage]) -> BGRAImage? {
        guard let first = images.first else { return nil }
        let frames = images.filter { $0.width == first.width && $0.height == first.height }
        guard frames.count > 1 else { return first }
        let count = first.pixels.count
        var out = [UInt8](repeating: 255, count: count)
        var values = [UInt8](repeating: 0, count: frames.count)
        let mid = frames.count / 2
        for i in 0..<count where i % 4 != 3 {
            for (m, f) in frames.enumerated() { values[m] = f.pixels[i] }
            values.sort()
            out[i] = values[mid]
        }
        return BGRAImage(width: first.width, height: first.height, pixels: out)
    }

    /// Mean absolute luma difference on a sparse grid (every `step` pixels); 0 for mismatched sizes.
    public static func meanAbsDifference(_ a: LumaImage, _ b: LumaImage, step: Int = 4) -> Double {
        guard a.width == b.width, a.height == b.height, step > 0 else { return 0 }
        var total = 0
        var samples = 0
        var y = 0
        while y < a.height {
            var x = 0
            while x < a.width {
                total += abs(Int(a[x, y]) - Int(b[x, y]))
                samples += 1
                x += step
            }
            y += step
        }
        return samples == 0 ? 0 : Double(total) / Double(samples)
    }

    /// Hand-free, still frames before the first and after the last hand frame (at least `margin` frames away),
    /// the last `count` of each. `motion[i]` = difference to the previous frame (`meanAbsDifference`).
    public static func quietFrames(
        handPresent: [Bool], motion: [Double], margin: Int = 10, maxMotion: Double = 3, count: Int = 15
    ) -> (lead: [Int], tail: [Int]) {
        let frames = handPresent.count
        let still = { (i: Int) -> Bool in !handPresent[i] && (i >= motion.count || motion[i] <= maxMotion) }
        guard let firstHand = handPresent.firstIndex(of: true), let lastHand = handPresent.lastIndex(of: true) else {
            return ([], Array((0..<frames).filter(still).suffix(count)))
        }
        let lead = (0..<max(0, firstHand - margin)).filter(still)
        let tail = (min(frames, lastHand + margin + 1)..<frames).filter(still)
        return (Array(lead.suffix(count)), Array(tail.suffix(count)))
    }

    /// Rec. 601 luma of the BGRA pixel starting at byte `i` (same weights as `BGRAImage.luma()`).
    @inline(__always) static func luma(_ px: UnsafeBufferPointer<UInt8>, _ i: Int) -> UInt8 {
        let b = Int(px[i])
        let g = Int(px[i + 1])
        let r = Int(px[i + 2])
        let y: Int = (r * 77 + g * 150 + b * 29) >> 8
        return UInt8(y)
    }

    /// Ridge contrast of every pixel (0 within `distance` of the border).
    static func ridgeImage(_ luma: LumaImage, distance d: Int) -> [Float] {
        let w = luma.width
        let h = luma.height
        var out = [Float](repeating: 0, count: w * h)
        guard w > 2 * d, h > 2 * d else { return out }
        let offsets = ridgeOffsets(distance: d, stride: w)
        luma.pixels.withUnsafeBufferPointer { px in
            out.withUnsafeMutableBufferPointer { o in
                for y in d..<(h - d) {
                    for x in d..<(w - d) {
                        let i = y * w + x
                        o[i] = ridge(px, i, offsets)
                    }
                }
            }
        }
        return out
    }

    /// Line offsets (horizontal, vertical, two diagonals) at `distance` for a buffer of row stride `stride`.
    static func ridgeOffsets(distance d: Int, stride: Int) -> (Int, Int, Int, Int) {
        let dd = max(1, Int((Double(d) / 2.0.squareRoot()).rounded()))
        return (d, d * stride, dd + dd * stride, dd - dd * stride)
    }

    /// Max over the 4 directions of `1 − center / min(side₁, side₂)`, clamped at 0: a dark thin line scores
    /// high; a step edge (only one side brighter) or a flat region scores ~0.
    @inline(__always) static func ridge(
        _ px: UnsafeBufferPointer<UInt8>, _ i: Int, _ o: (Int, Int, Int, Int)
    ) -> Float {
        let c = Float(px[i])
        var best: Float = 0
        func side(_ off: Int) {
            let s = Float(min(px[i + off], px[i - off]))
            if s > c { best = max(best, 1 - c / s) }
        }
        side(o.0)
        side(o.1)
        side(o.2)
        side(o.3)
        return best
    }

    /// 8 ring offsets at `radius` (axes and diagonals).
    static func ringOffsets(radius r: Int) -> [(Int, Int)] {
        let q = max(1, Int((Double(r) / 2.0.squareRoot()).rounded()))
        return [(r, 0), (-r, 0), (0, r), (0, -r), (q, q), (-q, q), (q, -q), (-q, -q)]
    }

    /// (r − b) / (r + g + b) at a pixel.
    @inline(__always) static func redness(_ image: BGRAImage, _ x: Int, _ y: Int) -> Float {
        let i = (y * image.width + x) * 4
        let b = Float(image.pixels[i])
        let g = Float(image.pixels[i + 1])
        let r = Float(image.pixels[i + 2])
        return (r - b) / max(r + g + b, 1)
    }

    /// Separable square max filter.
    static func maxFilter(_ values: [Float], width w: Int, height h: Int, radius r: Int) -> [Float] {
        guard r > 0 else { return values }
        var tmp = values
        for y in 0..<h {
            for x in 0..<w {
                var m: Float = 0
                for dx in max(0, x - r)...min(w - 1, x + r) { m = max(m, values[y * w + dx]) }
                tmp[y * w + x] = m
            }
        }
        var out = tmp
        for y in 0..<h {
            for x in 0..<w {
                var m: Float = 0
                for dy in max(0, y - r)...min(h - 1, y + r) { m = max(m, tmp[dy * w + x]) }
                out[y * w + x] = m
            }
        }
        return out
    }

    /// Position of a time-sorted centroid track at `time`: linear interpolation between the bracketing samples
    /// (at most `maxSpan` frames apart and `maxStep` px per frame), else extrapolation of up to half a frame past an
    /// end of the track from its last step; nil when the track does not cover `time`.
    static func trackPosition(
        _ track: [(time: Double, position: Vec2)], at time: Double, maxSpan: Double, p: Parameters
    ) -> Vec2? {
        guard !track.isEmpty else { return nil }
        let after = track.firstIndex { $0.time >= time }
        if let b = after, b > 0 {
            let s0 = track[b - 1]
            let s1 = track[b]
            let span = s1.time - s0.time
            guard span <= maxSpan, s0.position.distance(to: s1.position) <= p.maxStep * span else { return nil }
            return Vec2.lerp(s0.position, s1.position, (time - s0.time) / span)
        }
        // Before the first or after the last sample.
        let end = after == nil ? track.count - 1 : 0
        let inner = after == nil ? end - 1 : end + 1
        let overshoot = abs(time - track[end].time)
        guard overshoot <= 0.5 + 1e-9 else { return nil }
        guard inner >= 0, inner < track.count else { return track[end].position }
        let span = abs(track[end].time - track[inner].time)
        let step = track[end].position - track[inner].position
        guard span <= 1 + 1e-9, step.length <= p.maxStep * span else { return track[end].position }
        return track[end].position + step * (overshoot / span)
    }

    /// Per frame, keeps only the largest single-link cluster (link distance `radius`) of `onsets`.
    static func largestClusters(_ onsets: [InkPixelOnset], radius: Double) -> [InkPixelOnset] {
        var byFrame: [Int: [InkPixelOnset]] = [:]
        for o in onsets { byFrame[o.frame, default: []].append(o) }
        let r2 = radius * radius
        var out: [InkPixelOnset] = []
        for frame in byFrame.keys.sorted() {
            let pts = byFrame[frame]!
            var label = [Int](repeating: -1, count: pts.count)
            var sizes: [Int] = []
            for seed in pts.indices where label[seed] < 0 {
                let id = sizes.count
                label[seed] = id
                var stack = [seed]
                var size = 0
                while let i = stack.popLast() {
                    size += 1
                    for j in pts.indices where label[j] < 0 {
                        let dx = Double(pts[i].x - pts[j].x)
                        let dy = Double(pts[i].y - pts[j].y)
                        if dx * dx + dy * dy <= r2 {
                            label[j] = id
                            stack.append(j)
                        }
                    }
                }
                sizes.append(size)
            }
            let best = sizes.indices.max { sizes[$0] < sizes[$1] || (sizes[$0] == sizes[$1] && $0 > $1) }!
            out += pts.indices.filter { label[$0] == best }.map { pts[$0] }
        }
        return out
    }

    /// Onsets shared (within ±`frames`) by at least `fraction` of the other onsets within `radius` pixels: ink is laid
    /// in order along a stroke, so a small group dated well after the ink around it was hidden (or misaligned) and
    /// revealed late, not drawn then.
    static func agreeingOnsets(_ onsets: [InkPixelOnset], radius: Int, frames: Int, fraction: Double)
        -> [InkPixelOnset]
    {
        guard radius > 0, fraction > 0, !onsets.isEmpty else { return onsets }
        var index: [SIMD2<Int>: Int] = [:]
        for (i, o) in onsets.enumerated() { index[SIMD2(o.x, o.y)] = i }
        let r2 = radius * radius
        return onsets.filter { o in
            var total = 0
            var agree = 0
            for dy in -radius...radius {
                for dx in -radius...radius where (dx != 0 || dy != 0) && dx * dx + dy * dy <= r2 {
                    guard let j = index[SIMD2(o.x + dx, o.y + dy)] else { continue }
                    total += 1
                    if abs(onsets[j].frame - o.frame) <= frames { agree += 1 }
                }
            }
            let needed: Double = fraction * Double(total)
            return Double(agree) >= needed
        }
    }

    /// Joins segments separated by at most `gap` frames.
    static func mergeRuns(_ segments: [ReplayMetrics.Segment], gap: Int) -> [ReplayMetrics.Segment] {
        var out: [ReplayMetrics.Segment] = []
        for s in segments {
            if let last = out.last, s.start - last.end <= gap {
                out[out.count - 1] = ReplayMetrics.Segment(start: last.start, length: s.end - last.start)
            } else {
                out.append(s)
            }
        }
        return out
    }
}
