import Foundation

/// One frame's ink-trail evidence.
struct InkReading: Sendable, Equatable {
    /// Evidence in [-1, 1]: +1 = new ink at the recently visited tip positions (the pen was down there),
    /// -1 = the tip moved on and left clean desk behind (it was up), 0 = nothing to judge.
    var evidence: Double = 0
    /// Recent trail positions judged to carry new ink.
    var found = 0
    /// Recent trail positions judged clean.
    var clean = 0
    /// Darkest background ratio (current / background) found at the judged positions (1 = no change).
    var minRatio: Double = 1
}

/// New ink behind the tip.
///
/// Keeps a short trail of visited tip positions. Once the tip has moved at least `minDistance` away from a
/// position, that position is observable again: a thin dark line there (`RegionMask.ink`: much darker than both
/// sides, unlike a wide faint shadow) that is darker than the background model (the desk as it looked before the pen
/// arrived; unknown counts as new) means the pen drew there; a clean window means it moved on in the air. Found ink
/// counts less the older the visit (the pen may have stopped and lifted since); clean desk counts fully. Positions
/// where the tip dwelt for several frames are ignored (ink there is stale by the time it can be seen), and so are
/// positions the pen body now lies over (a pen pushed away from the grip covers its own trail; a light pen body there
/// would read as clean desk). A window showing an old line (ink the background already had) is not clean: the pen may
/// be retracing old ink. While the pen is down and the tip keeps moving with nothing judgeable (trail under the pen),
/// ink seen in the last frames weakly persists unless a clean trail appeared since.
struct InkTrailSignal: Sendable {
    struct Entry: Sendable, Equatable {
        var position: Vec2
        var firstFrame: Int
        var lastFrame: Int
    }

    /// Current/background ratio at or below which a thin dark line is new ink (unknown background counts as new).
    static let inkRatio = 0.85
    /// Ratio at or above which a position is clean.
    static let cleanRatio = 0.88
    /// Frames an entry stays in the trail.
    static let memoryFrames = 12
    /// Oldest entry (frames since last visit) that may still be judged.
    static let maxAge = 5
    /// Longest dwell (frames) for an entry to be judged.
    static let maxDwell = 3

    private(set) var trail: [Entry] = []
    private var lastTip: Vec2?
    private var lastFoundFrame = Int.min / 2
    private var lastCleanFrame = Int.min / 2

    /// Weight of ink found at a position last visited `age` frames ago.
    static func recency(_ age: Int) -> Double { age <= 2 ? 1 : (age == 3 ? 0.5 : 0) }

    /// Forgets the trail.
    mutating func reset() { self = InkTrailSignal() }

    /// Minimum tip travel (pixels) before a visited position is judged.
    static func minDistance(palm: Double) -> Double { max(6, 0.04 * palm) }

    /// Search radius (pixels) around a visited position (covers tip jitter and the line width).
    static func searchRadius(palm: Double) -> Int { Int(max(3, 0.026 * palm).rounded()) }

    /// Old-line pixels (thin dark line the background already had) in a judged window from which it is not clean.
    static let oldLinePixels = 2

    /// Judges the trail against the current frame, then records `tip` (pixel space) for frame `frame`. `pen` (the
    /// refined pen at `tip`) excludes trail positions under the pen body; `isDown` is the current contact state (only a
    /// down pen keeps recent ink alive while nothing can be judged).
    mutating func update(
        tip: Vec2?, frame: Int, roi: SmoothedROI, background: BackgroundModel, mask: RegionMask, palm: Double,
        pen: PenObservation? = nil, isDown: Bool = true
    ) -> InkReading {
        var reading = InkReading()
        if let tip {
            let minDist = Self.minDistance(palm: palm)
            let radius = Self.searchRadius(palm: palm)
            var judged = 0
            var foundWeight = 0.0
            var cleanWeight = 0.0
            for e in trail.reversed() {
                guard judged < 3 else { break }
                let age = frame - e.lastFrame
                guard age >= 1, age <= Self.maxAge else { continue }
                guard e.lastFrame - e.firstFrame <= Self.maxDwell, e.position.distance(to: tip) >= minDist else {
                    continue
                }
                if let pen, Self.isUnderPen(e.position, pen: pen, margin: Double(radius)) { continue }
                guard
                    let ratio = Self.darkness(
                        at: e.position, radius: radius, roi: roi, background: background, mask: mask, frame: frame)
                else { continue }
                judged += 1
                reading.minRatio = min(reading.minRatio, ratio.ratio)
                if ratio.ink {
                    // Ink says the pen was down `age` frames ago; that says less about now the older it is (the pen
                    // may have stopped and lifted since).
                    reading.found += 1
                    foundWeight += Self.recency(age)
                } else if ratio.clean {
                    // The tip moved on without drawing: strong evidence of hovering, whatever the age.
                    reading.clean += 1
                    cleanWeight += 1
                }
            }
            let total = Double(reading.found + reading.clean)
            if total > 0 {
                reading.evidence = (foundWeight - cleanWeight) / total
                if reading.found > 0 { lastFoundFrame = frame }
                if reading.clean > 0 { lastCleanFrame = frame }
            } else if isDown, let last = lastTip, last.distance(to: tip) >= 0.5 * minDist, frame - lastFoundFrame <= 3,
                lastCleanFrame < lastFoundFrame
            {
                // Still moving, nothing judgeable yet (e.g. the trail is under the pen): ink seen a moment ago and
                // no clean trail since — a pen lifting while it moves leaves clean desk behind within a frame or two.
                // Only keeps a stroke alive: while up it would start one from a single (possibly old) ink reading.
                reading.evidence = 0.5
            }
            lastTip = tip
            record(tip, frame: frame, mergeRadius: minDist)
        } else {
            lastTip = nil
        }
        trail.removeAll { frame - $0.lastFrame > Self.memoryFrames }
        return reading
    }

    /// Whether `p` lies over the body of `pen` (between the tip and the grip, within the body radius plus `margin`).
    static func isUnderPen(_ p: Vec2, pen: PenObservation, margin: Double) -> Bool {
        let v = p - pen.tip
        let along = v.dot(pen.axis)
        let across = abs(v.dot(pen.axis.perpendicular))
        return along > 0 && along < pen.length && across < pen.radius + margin
    }

    /// Marks recent trail positions in `mask` (`RegionMask.trail`) so the background model keeps them frozen.
    func markKeepOut(_ mask: inout RegionMask, frame: Int, palm: Double) {
        let r = Double(Self.searchRadius(palm: palm)) + 4
        for e in trail where frame - e.lastFrame <= Self.memoryFrames {
            mask.fillCapsule(e.position, e.position, ra: r, rb: r, bit: RegionMask.trail)
        }
    }

    private mutating func record(_ tip: Vec2, frame: Int, mergeRadius: Double) {
        if let i = trail.lastIndex(where: { frame - $0.lastFrame <= 6 && $0.position.distance(to: tip) <= mergeRadius })
        {
            trail[i].lastFrame = frame
        } else {
            trail.append(Entry(position: tip, firstFrame: frame, lastFrame: frame))
        }
    }

    /// Judges the window around `p` on frame `frame`: ink = thin dark line pixels (`RegionMask.ink`) that are new
    /// (darker than the background model, where known); clean = no new thin dark line, fewer than `oldLinePixels` old
    /// ones and no darkening. Ratios are
    /// divided by the window's own gain (median current/background of its non-ink pixels), so exposure drift and a
    /// hand shadow over old ink do not read as new ink. Stale background pixels are ignored. Nil when too little of
    /// the window is observable.
    static func darkness(
        at p: Vec2, radius: Int, roi: SmoothedROI, background: BackgroundModel, mask: RegionMask, frame: Int
    ) -> (ratio: Double, ink: Bool, clean: Bool)? {
        let cx = Int(p.x.rounded(.down))
        let cy = Int(p.y.rounded(.down))
        // "Clean" looks a little wider than "ink" so tip jitter does not make a drawn line look missing.
        let wide = radius + 2
        var total = 0
        var valid = 0
        var desk: [Float] = []
        var lines: [(ratio: Float, inner: Bool)] = []
        desk.reserveCapacity((2 * wide + 1) * (2 * wide + 1))
        for y in (cy - wide)...(cy + wide) {
            for x in (cx - wide)...(cx + wide) {
                let inner = abs(x - cx) <= radius && abs(y - cy) <= radius
                if inner { total += 1 }
                let bits = mask.value(at: Vec2(Double(x) + 0.5, Double(y) + 0.5))
                guard bits & RegionMask.body == 0, let v = roi.value(x: x, y: y) else { continue }
                // Unknown background (never seen before the pen got here): a thin dark line there counts as new.
                var ratio: Float = 0
                switch background.sample(x: x, y: y, frame: frame) {
                case .stale: continue
                case .unknown: break
                case .fresh(let b): ratio = b > 4 ? v / b : 0
                }
                if inner { valid += 1 }
                if bits & RegionMask.inkCore != 0 {
                    lines.append((ratio, inner))
                } else if bits & RegionMask.ink != 0 {
                    continue
                } else if ratio > 0 {
                    desk.append(ratio)
                }
            }
        }
        guard valid * 5 >= total * 2 else { return nil }
        var gain: Float = 1
        var minRatio: Float = 1
        if desk.count >= 8 {
            desk.sort()
            gain = min(max(desk[desk.count / 2], 0.3), 2)
            minRatio = desk[0] / gain
        }
        let threshold = Float(inkRatio) * gain
        let newInner = lines.filter { $0.inner && $0.ratio <= threshold }.count
        let newNear = lines.filter { $0.ratio <= threshold }.count
        let ink = newInner >= 2
        let oldNear = lines.count - newNear
        let clean = newNear == 0 && oldNear < oldLinePixels && Double(minRatio) >= cleanRatio
        return (Double(minRatio), ink, clean)
    }
}
