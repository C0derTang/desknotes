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
/// where the tip dwelt for several frames are ignored (ink there is stale by the time it can be seen). While the tip
/// keeps moving with nothing judgeable (trail under the pen), ink seen in the last frames weakly persists unless a
/// clean trail appeared since.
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

    /// Judges the trail against the current frame, then records `tip` (pixel space) for frame `frame`.
    mutating func update(
        tip: Vec2?, frame: Int, roi: SmoothedROI, background: BackgroundModel, mask: RegionMask, palm: Double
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
                guard
                    let ratio = Self.darkness(
                        at: e.position, radius: radius, roi: roi, background: background, mask: mask)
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
            } else if let last = lastTip, last.distance(to: tip) >= 0.5 * minDist, frame - lastFoundFrame <= 3,
                lastCleanFrame < lastFoundFrame
            {
                // Still moving, nothing judgeable yet (e.g. the trail is under the pen): ink seen a moment ago and
                // no clean trail since — a pen lifting while it moves leaves clean desk behind within a frame or two.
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

    /// Judges the window around `p`: ink = thin dark line pixels (`RegionMask.ink`) that are new (darker than the
    /// background model, where known); clean = no thin dark line and no darkening. Nil when too little of the
    /// window is observable.
    static func darkness(
        at p: Vec2, radius: Int, roi: SmoothedROI, background: BackgroundModel, mask: RegionMask
    ) -> (ratio: Double, ink: Bool, clean: Bool)? {
        let cx = Int(p.x.rounded(.down))
        let cy = Int(p.y.rounded(.down))
        var minRatio = 1.0
        var valid = 0
        var total = 0
        var newInk = 0
        var nearInk = 0
        // "Clean" looks a little wider than "ink" so tip jitter does not make a drawn line look missing.
        let wide = radius + 2
        for y in (cy - wide)...(cy + wide) {
            for x in (cx - wide)...(cx + wide) {
                let inner = abs(x - cx) <= radius && abs(y - cy) <= radius
                if inner { total += 1 }
                let c = Vec2(Double(x) + 0.5, Double(y) + 0.5)
                let bits = mask.value(at: c)
                guard bits & RegionMask.body == 0, let v = roi.value(x: x, y: y) else { continue }
                if inner { valid += 1 }
                // Unknown background (never seen before the pen got here): a thin dark line counts as new ink.
                var ratio = 0.0
                if let b = background.value(x: x, y: y), b > 4 {
                    ratio = Double(v) / Double(b)
                    minRatio = min(minRatio, ratio)
                }
                if bits & RegionMask.ink != 0, ratio <= inkRatio {
                    nearInk += 1
                    if inner { newInk += 1 }
                }
            }
        }
        guard valid * 5 >= total * 2 else { return nil }
        let ink = newInk >= 2
        let clean = nearInk == 0 && minRatio >= cleanRatio
        return (minRatio, ink, clean)
    }
}
