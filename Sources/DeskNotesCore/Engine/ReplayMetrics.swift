import Foundation

/// Pure metric helpers used by the `desknotes-replay` tool: boolean-sequence segmenting, flicker counting,
/// precision/recall, tip error statistics, transition latencies and navigation totals.
public enum ReplayMetrics {
    /// A run of consecutive `true` frames: `start ..< start + length`.
    public struct Segment: Sendable, Equatable {
        public var start: Int
        public var length: Int
        /// Index one past the last frame of the run.
        public var end: Int { start + length }

        /// Creates a segment.
        public init(start: Int, length: Int) {
            self.start = start
            self.length = length
        }
    }

    /// Maximal runs of `true` in `flags`.
    public static func segments(_ flags: [Bool]) -> [Segment] {
        var result: [Segment] = []
        var runStart: Int?
        for (i, flag) in flags.enumerated() {
            if flag, runStart == nil { runStart = i }
            if !flag, let s = runStart {
                result.append(Segment(start: s, length: i - s))
                runStart = nil
            }
        }
        if let s = runStart { result.append(Segment(start: s, length: flags.count - s)) }
        return result
    }

    /// Number of `true` runs shorter than `minLength` frames (default 3): ink that appeared and vanished again.
    public static func flickerCount(_ flags: [Bool], minLength: Int = 3) -> Int {
        segments(flags).filter { $0.length < minLength }.count
    }

    /// Per-frame binary classification counts.
    public struct Confusion: Sendable, Equatable {
        public var truePositives = 0
        public var falsePositives = 0
        public var falseNegatives = 0
        public var trueNegatives = 0

        /// Creates empty counts.
        public init() {}

        /// tp / (tp + fp); 0 when nothing was predicted positive.
        public var precision: Double {
            let d = truePositives + falsePositives
            return d == 0 ? 0 : Double(truePositives) / Double(d)
        }

        /// tp / (tp + fn); 0 when there is no positive truth.
        public var recall: Double {
            let d = truePositives + falseNegatives
            return d == 0 ? 0 : Double(truePositives) / Double(d)
        }

        /// Harmonic mean of precision and recall; 0 when both are 0.
        public var f1: Double {
            let p = precision
            let r = recall
            return p + r == 0 ? 0 : 2 * p * r / (p + r)
        }
    }

    /// Compares two sequences frame by frame (extra frames of the longer one are ignored).
    public static func confusion(predicted: [Bool], truth: [Bool]) -> Confusion {
        var c = Confusion()
        for (p, t) in zip(predicted, truth) {
            switch (p, t) {
            case (true, true): c.truePositives += 1
            case (true, false): c.falsePositives += 1
            case (false, true): c.falseNegatives += 1
            case (false, false): c.trueNegatives += 1
            }
        }
        return c
    }

    /// Linear-interpolated percentile (`p` in 0...1) of `values`; nil when empty.
    public static func percentile(_ values: [Double], _ p: Double) -> Double? {
        guard !values.isEmpty else { return nil }
        let sorted = values.sorted()
        let position = min(max(p, 0), 1) * Double(sorted.count - 1)
        let lower = Int(position.rounded(.down))
        let upper = min(lower + 1, sorted.count - 1)
        let fraction = position - Double(lower)
        return sorted[lower] + (sorted[upper] - sorted[lower]) * fraction
    }

    /// Arithmetic mean; nil when empty.
    public static func mean(_ values: [Double]) -> Double? {
        values.isEmpty ? nil : values.reduce(0, +) / Double(values.count)
    }

    /// Tip error distribution.
    public struct TipErrorStats: Sendable, Equatable {
        /// Frames where a tip existed in the ground truth.
        public var truthFrames: Int
        /// Of those, frames where a tip was detected.
        public var detectedFrames: Int
        /// detectedFrames / truthFrames (0 when no truth frames).
        public var detectionRate: Double
        /// Median error (pixels) over detected frames.
        public var median: Double?
        /// 95th percentile error (pixels) over detected frames.
        public var p95: Double?
    }

    /// `errors` holds one entry per ground-truth-tip frame: the pixel error, or nil when no tip was detected.
    public static func tipErrorStats(_ errors: [Double?]) -> TipErrorStats {
        let found = errors.compactMap { $0 }
        let rate = errors.isEmpty ? 0 : Double(found.count) / Double(errors.count)
        return TipErrorStats(
            truthFrames: errors.count, detectedFrames: found.count, detectionRate: rate,
            median: percentile(found, 0.5), p95: percentile(found, 0.95))
    }

    /// Frame delays between true pen-down/up transitions and the predicted ones.
    public struct Latencies: Sendable, Equatable {
        /// Per truth segment: frames from its start to the first predicted-down frame inside it.
        public var began: [Int]
        /// Per truth segment: frames from its end to the first predicted-up frame at or after it.
        public var ended: [Int]
        /// Truth segments with no predicted-down frame inside them.
        public var missed: Int
    }

    /// Latencies of `predicted` relative to the truth segments of `truth`.
    public static func latencies(predicted: [Bool], truth: [Bool]) -> Latencies {
        var result = Latencies(began: [], ended: [], missed: 0)
        for seg in segments(truth) {
            if let hit = (seg.start..<min(seg.end, predicted.count)).first(where: { predicted[$0] }) {
                result.began.append(hit - seg.start)
            } else {
                result.missed += 1
            }
            var j = seg.end
            while j < predicted.count, predicted[j] { j += 1 }
            result.ended.append(j - seg.end)
        }
        return result
    }

    /// Per-timestamp flags: true when the timestamp lies inside any `[start, end]` interval.
    public static func intervalFlags(timestamps: [Double], intervals: [(start: Double, end: Double)]) -> [Bool] {
        timestamps.map { t in intervals.contains { t >= $0.start && t <= $0.end } }
    }

    /// Frame-level precision / recall / F1 where a frame matches when the other sequence is positive within
    /// ±`tolerance` frames (ground truth from ink onset lags the touch by a frame or two); 0 tolerance is the plain
    /// confusion.
    public struct ToleranceScore: Sendable, Equatable {
        public var precision: Double
        public var recall: Double
        public var f1: Double
    }

    /// Scores `predicted` against `truth` with a ±`tolerance` frame window (sequences are compared over their
    /// common length).
    public static func toleranceScore(predicted: [Bool], truth: [Bool], tolerance: Int) -> ToleranceScore {
        let n = min(predicted.count, truth.count)
        let k = max(tolerance, 0)
        func near(_ flags: [Bool], _ i: Int) -> Bool {
            (max(0, i - k)...min(n - 1, i + k)).contains { flags[$0] }
        }
        var hitP = 0
        var predictedCount = 0
        var hitT = 0
        var truthCount = 0
        for i in 0..<n {
            if predicted[i] {
                predictedCount += 1
                if near(truth, i) { hitP += 1 }
            }
            if truth[i] {
                truthCount += 1
                if near(predicted, i) { hitT += 1 }
            }
        }
        let p = predictedCount == 0 ? 0 : Double(hitP) / Double(predictedCount)
        let r = truthCount == 0 ? 0 : Double(hitT) / Double(truthCount)
        return ToleranceScore(precision: p, recall: r, f1: p + r == 0 ? 0 : 2 * p * r / (p + r))
    }

    /// Tip errors against labels: for every frame where `predicted[i]` exists and `down[i]`, the distance to the
    /// nearest label tip within ±`tolerance` frames (frames without one are skipped). Same units as the inputs.
    public static func labelTipErrors(predicted: [Vec2?], down: [Bool], labels: [Vec2?], tolerance: Int) -> [Double] {
        let n = min(predicted.count, down.count, labels.count)
        let k = max(tolerance, 0)
        var errors: [Double] = []
        for i in 0..<n where down[i] {
            guard let p = predicted[i] else { continue }
            let near = (max(0, i - k)...min(n - 1, i + k)).compactMap { labels[$0]?.distance(to: p) }
            if let best = near.min() { errors.append(best) }
        }
        return errors
    }

    /// Index of the frame whose timestamp is nearest to each of `times`, or nil when it is farther than half the
    /// median frame interval. `timestamps` must be sorted.
    public static func nearestFrames(_ times: [Double], timestamps: [Double]) -> [Int?] {
        guard !timestamps.isEmpty else { return times.map { _ in nil } }
        let steps = zip(timestamps.dropFirst(), timestamps).map { $0 - $1 }
        let half = 0.5 * (percentile(steps, 0.5) ?? .infinity) + 1e-9
        return times.map { t in
            var lo = 0
            var hi = timestamps.count - 1
            while lo < hi {
                let mid = (lo + hi) / 2
                if timestamps[mid] < t { lo = mid + 1 } else { hi = mid }
            }
            let candidates = [lo - 1, lo].filter { $0 >= 0 && $0 < timestamps.count }
            let best = candidates.min { abs(timestamps[$0] - t) < abs(timestamps[$1] - t) }!
            return abs(timestamps[best] - t) <= half ? best : nil
        }
    }

    /// Sum of pan deltas and product of zoom scales over `events`.
    public static func navigationTotals(_ events: [NavigationEvent]) -> (pan: Vec2, zoom: Double) {
        var pan = Vec2.zero
        var zoom = 1.0
        for event in events {
            switch event {
            case .pan(let delta): pan += delta
            case .zoom(let scale, _): zoom *= scale
            case .ended: break
            }
        }
        return (pan, zoom)
    }
}
