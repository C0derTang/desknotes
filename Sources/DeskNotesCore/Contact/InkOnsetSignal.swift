import Foundation

/// One frame's ink-onset reading.
struct InkOnsetReading: Sendable, Equatable {
    /// Ink pixels that appeared this frame (new ink on two consecutive frames) around the tip.
    var appeared = 0
    /// Weighted appearances over the last `InkOnsetSignal.recentFrames` frames (frame k back weighs 1 / (k + 1)).
    var recent = 0.0
    /// Tip travel (pixels) over the frames since the last appearance (at most `InkOnsetSignal.travelFrames`), counted
    /// where the vacated spot showed clean desk.
    var travelSinceInk = 0.0
    /// Pixels of the search disc that could be observed this frame (not covered by the pen or a hand).
    var observed = 0
    /// Frames among the last three (this one included) with an appearance.
    var activeFrames = 0
    /// The vacated spot showed old lines only: the tip moved over old ink, where ink says nothing either way.
    var overOldInk = false
}

/// Fresh ink appearing around the tip: the online counterpart of the ink-onset labels.
///
/// Every frame, the pixels of a disc around the tip (minus a small hole at the tip, where the dark nib sits; the disc
/// grows with the tip's speed) that are part of a thin dark line (`RegionMask.inkCore`), not covered by the pen or a
/// hand, outside the predicted pen shadow (whose apex is thin and dark too), and clearly darker than the background model are *candidates*. Paper sliding under the hand moves old lines
/// by a few pixels, so the comparison is against the darkest background value within `slack` pixels; a hand's soft
/// shadow (or the pen's) darkens a whole neighbourhood, so the ratio is taken relative to the local gain (current /
/// background on a ring around the pixel). A candidate that is still a candidate on the next frame — wherever the tip
/// is by then — *appears*, once per pixel (until the pixel reads plain desk again): a pen resting on old ink, or a transient dark nib or shadow
/// apex moving over the paper, does not keep adding to the count. Only pixels seen as plain desk (uncovered, no line)
/// within `maxHiddenFrames` can appear: ink uncovered later (the pen's shadow or the hand moving off it) may be old, and
/// would otherwise read as writing while the pen lifts; old lines (ink, rules, grain) darkened by a shadow edge never
/// appear. Unknown or stale background never counts as new.
///
/// Writing makes ink appear behind the nib every frame or two; hovering makes none, however the tip moves.
/// Storage (one flag per image pixel) is allocated once per image size; per frame only the disc is scanned.
struct InkOnsetSignal: Sendable {
    /// Ratio (current / darkest nearby background, over the local gain) at or below which a line pixel is new ink.
    static let newRatio: Float = 0.8
    /// Background search slack (pixels) absorbing paper drift.
    static let slack = 2
    /// Frames of appearance history kept for `recent`.
    static let recentFrames = 2
    /// A candidate only appears when the pixel was seen clean (uncovered, no line) at most this many frames before:
    /// ink revealed from under the pen, its shadow or the hand after longer may be old.
    static let maxHiddenFrames: Int32 = 6
    /// Smallest judged-clean fraction of the vacated spot for the travel to count.
    static let minCleanFraction = 0.6
    /// Smallest net tip displacement (pixels over the last three frames) for appearances to count.
    static let minWritingMotion = 2.0
    /// Frames of clean travel summed into `travelSinceInk`.
    static let travelFrames = 8
    /// Largest number of pending candidates carried to the next frame.
    static let maxPending = 4096

    private(set) var width = 0
    private(set) var height = 0
    /// Per pixel: already appeared (counted once until the pixel is seen as plain desk again).
    private var counted: [Bool] = []
    /// Per pixel: last frame it was seen as plain desk (uncovered, no thin dark line).
    private var cleanStamp: [Int32] = []
    /// Candidates of the previous frame (pixel indices), re-tested on the next one.
    private var pending: [Int32] = []
    private var pendingFrame = Int.min / 2
    /// Appearances of the last `recentFrames` frames (newest last).
    private var history: [Int] = []
    /// Whether each of the last three frames had an appearance (newest last).
    private var active: [Bool] = []
    private var lastTip: Vec2?
    /// Clean travel of the frames since the last appearance (at most `travelFrames`).
    private var travelSteps: [Double] = []
    /// Recent tip positions (newest last, at most 4).
    private var recentTips: [Vec2] = []

    /// Forgets everything.
    mutating func reset() { self = InkOnsetSignal() }

    /// Outer radius (pixels) of the search disc for a tip that moved `step` pixels since the last frame.
    static func outerRadius(palm: Double, step: Double) -> Double {
        let base = max(14, 0.09 * palm)
        return base + min(1.5 * step, 0.1 * palm)
    }
    /// Radius (pixels) of the hole around the tip estimate (the dark nib plus the estimate's own error).
    static func innerRadius(palm: Double) -> Double { max(7, 0.03 * palm) }

    /// Measures appearances around `tip` (pixel space) on frame `frame`. `roi`/`mask` share a rect that should
    /// contain the disc; `mask` has the ink, body and hand bits set. A nil tip only advances the history.
    mutating func update(
        tip: Vec2?, frame: Int, roi: SmoothedROI, background: BackgroundModel, mask: RegionMask, palm: Double
    ) -> InkOnsetReading {
        var reading = InkOnsetReading()
        guard let tip, background.width > 0, !roi.rect.isEmpty else {
            lastTip = nil
            recentTips.removeAll(keepingCapacity: true)
            pending.removeAll(keepingCapacity: true)
            push(0)
            return reading
        }
        if width != background.width || height != background.height {
            width = background.width
            height = background.height
            counted = [Bool](repeating: false, count: width * height)
            cleanStamp = [Int32](repeating: Int32.min / 2, count: width * height)
            pending.removeAll(keepingCapacity: true)
        }
        var appeared = 0
        let now = Int32(truncatingIfNeeded: frame)
        // 1. Last frame's candidates that are still new ink appear.
        if pendingFrame == frame - 1 {
            for index in pending {
                let i = Int(index)
                guard !counted[i], now - cleanStamp[i] <= Self.maxHiddenFrames + 1 else { continue }
                let x = i % width
                let y = i / width
                guard judge(x: x, y: y, roi: roi, background: background, mask: mask, frame: frame) == .newInk else {
                    continue
                }
                counted[i] = true
                appeared += 1
            }
        }
        pending.removeAll(keepingCapacity: true)
        pendingFrame = frame

        // 2. New candidates in the disc around the tip.
        let step = lastTip.map { $0.distance(to: tip) } ?? 0
        // Writing moves the nib: ink "appearing" around a tip that has not got anywhere over the last three frames
        // (net displacement, so estimate jitter cancels) is the page sliding or a shadow edge, not a stroke (the pixels
        // are still marked as seen).
        recentTips.append(tip)
        if recentTips.count > 4 { recentTips.removeFirst(recentTips.count - 4) }
        let still = recentTips.count < 4 || recentTips[0].distance(to: tip) < Self.minWritingMotion
        if still { appeared = 0 }
        let outer = Self.outerRadius(palm: palm, step: step)
        let inner = Self.innerRadius(palm: palm)
        let outer2 = outer * outer
        let inner2 = inner * inner
        let r = Int(outer.rounded(.up))
        let cx = Int(tip.x.rounded(.down))
        let cy = Int(tip.y.rounded(.down))
        let rect = roi.rect
        let x0 = max(cx - r, rect.x0)
        let x1 = min(cx + r, rect.x1 - 1)
        let y0 = max(cy - r, rect.y0)
        let y1 = min(cy + r, rect.y1 - 1)
        var observed = 0
        if x0 <= x1, y0 <= y1, mask.rect == rect {
            // Plain and covered pixels (the vast majority) are classified from the mask bits directly; only line
            // pixels go through `judge`.
            let rw = rect.width
            for y in y0...y1 {
                let dy = Double(y) + 0.5 - tip.y
                let maskRow = (y - rect.y0) * rw - rect.x0
                for x in x0...x1 {
                    let dx = Double(x) + 0.5 - tip.x
                    let d2 = dx * dx + dy * dy
                    guard d2 <= outer2, d2 >= inner2 else { continue }
                    let bits = mask.bits[maskRow + x]
                    guard bits & RegionMask.body == 0 else { continue }
                    observed += 1
                    let i = y * width + x
                    guard bits & RegionMask.inkCore != 0 else {
                        // Plain desk again (the page moved, or the ink is gone): a later line here is new ink again.
                        cleanStamp[i] = now
                        counted[i] = false
                        continue
                    }
                    guard !counted[i], now - cleanStamp[i] <= Self.maxHiddenFrames, pending.count < Self.maxPending,
                        judge(x: x, y: y, roi: roi, background: background, mask: mask, frame: frame) == .newInk
                    else { continue }
                    pending.append(Int32(i))
                }
            }
        }
        // Travel only counts where the vacated spot shows clean desk: a pen lying over its own fresh trail hides the
        // ink, and ink there that cannot be judged new (never-seen background) is no evidence of hovering either.
        // Only the last `travelFrames` frames count: an old clean stretch says nothing once the pen may have touched.
        let trail = lastTip.map { cleanTrail($0, roi: roi, background: background, mask: mask, frame: frame) }
        let clean = trail?.fraction ?? 0
        reading.overOldInk = trail?.oldLine ?? false
        lastTip = tip
        if appeared > 0 { travelSteps.removeAll(keepingCapacity: true) }
        travelSteps.append(step * clean)
        if travelSteps.count > Self.travelFrames { travelSteps.removeFirst(travelSteps.count - Self.travelFrames) }
        let travel = travelSteps.reduce(0, +)
        push(appeared)
        reading.appeared = appeared
        reading.observed = observed
        reading.travelSinceInk = travel
        var weighted = 0.0
        for (k, n) in history.reversed().enumerated() { weighted += Double(n) / Double(k + 1) }
        reading.recent = weighted
        reading.activeFrames = active.filter { $0 }.count
        return reading
    }

    /// How clearly the spot around `p` (within 6 px, covering tip noise) shows clean desk: the fraction of samples that
    /// are plain desk, or 0 when any sample is a line (new, unjudgeable, or old — the pen may be writing over old ink)
    /// or fewer than `minCleanFraction` of them are plain.
    /// `oldLine` reports whether the spot shows an old line (and no new one): the tip moved over old ink.
    func cleanTrail(
        _ p: Vec2, roi: SmoothedROI, background: BackgroundModel, mask: RegionMask, frame: Int
    ) -> (fraction: Double, oldLine: Bool) {
        var open = 0
        var total = 0
        var old = false
        var line = false
        let cx = Int(p.x.rounded(.down))
        let cy = Int(p.y.rounded(.down))
        for oy in stride(from: -6, through: 6, by: 2) {
            for ox in stride(from: -6, through: 6, by: 2) {
                total += 1
                switch judge(x: cx + ox, y: cy + oy, roi: roi, background: background, mask: mask, frame: frame) {
                case .newInk, .unjudgeable: line = true
                case .oldLine: old = true
                case .plain: open += 1
                case .covered: break
                }
            }
        }
        if line || old { return (0, old && !line) }
        // A mostly covered spot (the pen lying over its own trail) says nothing: the ink may be under the pen.
        let fraction = Double(open) / Double(total)
        return (fraction >= Self.minCleanFraction ? fraction : 0, false)
    }

    private mutating func push(_ n: Int) {
        active.append(n > 0)
        if active.count > 3 { active.removeFirst(active.count - 3) }
        history.append(n)
        if history.count > Self.recentFrames { history.removeFirst(history.count - Self.recentFrames) }
    }

    /// What one pixel shows.
    enum Look: Equatable {
        /// Covered by the pen or a hand (or outside the ROI).
        case covered
        /// Desk without a thin dark line.
        case plain
        /// A thin dark line the background model already had (old ink, rules, grain).
        case oldLine
        /// A thin dark line clearly darker than the background around it.
        case newInk
        /// A line whose age cannot be told (inside the predicted pen shadow, unknown or stale background).
        case unjudgeable
    }

    /// Classifies (x, y). New ink is compared with the darkest fresh background within the slack, relative to the local
    /// gain (median current / background on a ring of radius 4, skipping covered and line pixels).
    func judge(x: Int, y: Int, roi: SmoothedROI, background: BackgroundModel, mask: RegionMask, frame: Int) -> Look {
        let bits = mask.value(at: Vec2(Double(x) + 0.5, Double(y) + 0.5))
        guard bits & RegionMask.body == 0, let v = roi.value(x: x, y: y) else { return .covered }
        guard bits & RegionMask.inkCore != 0 else { return .plain }
        guard bits & RegionMask.penShadow == 0 else { return .unjudgeable }
        var darkest = Float.greatestFiniteMagnitude
        let s = Self.slack
        for oy in -s...s {
            for ox in -s...s {
                guard case .fresh(let b) = background.sample(x: x + ox, y: y + oy, frame: frame) else {
                    return .unjudgeable
                }
                darkest = min(darkest, b)
            }
        }
        guard darkest > 4 else { return .unjudgeable }
        // Fixed-size storage (no per-pixel heap allocation), insertion-sorted as it fills.
        var ratios = SIMD8<Float>()
        var count = 0
        for (ox, oy) in Self.ring {
            let px = x + ox
            let py = y + oy
            let ringBits = mask.value(at: Vec2(Double(px) + 0.5, Double(py) + 0.5))
            guard ringBits & (RegionMask.body | RegionMask.ink) == 0, let c = roi.value(x: px, y: py),
                case .fresh(let b) = background.sample(x: px, y: py, frame: frame), b > 4
            else { continue }
            let r = c / b
            var k = count
            while k > 0, ratios[k - 1] > r {
                ratios[k] = ratios[k - 1]
                k -= 1
            }
            ratios[k] = r
            count += 1
        }
        guard count >= 3 else { return .unjudgeable }
        let gain = min(max(ratios[count / 2], 0.3), 2)
        return v / darkest <= Self.newRatio * gain ? .newInk : .oldLine
    }

    private static let ring = [(4, 0), (-4, 0), (0, 4), (0, -4), (3, 3), (-3, 3), (3, -3), (-3, -3)]
}
