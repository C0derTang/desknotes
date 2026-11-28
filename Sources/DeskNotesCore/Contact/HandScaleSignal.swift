import Foundation

/// One frame's hand-scale reading.
struct HandScaleReading: Sendable, Equatable {
    /// Smoothed palm size / desk-level baseline (1 = at writing height, > 1 = lifted toward the camera).
    var ratio: Double = 1
    /// Evidence in [-1, 0.5]: negative when the hand looks lifted.
    var evidence: Double = 0
    /// Trust in the baseline, 0...1 (grows with the number of writing frames it was learned from).
    var confidence: Double = 0
    /// Running relative palm-size jitter (median absolute deviation / baseline) learned while writing.
    var jitter: Double = 0
}

/// Apparent hand size vs. a running desk-level baseline.
///
/// The camera looks down from ~35 cm, so a hand lifted with the pen looks slightly bigger. The palm size is the mean
/// of the wrist–indexMCP, wrist–littleMCP and indexMCP–littleMCP distances and is only used when all three joints are
/// present (a missing joint changes which edges are averaged and fakes a size change). The baseline is a
/// low-percentile tracker of the (lightly smoothed) palm size, learned only while the estimator reports writing, and
/// the lift thresholds scale with the palm-size jitter measured over the same frames (landmark noise and hand pose
/// changes differ a lot between trackers and users).
struct HandScaleSignal: Sendable {
    /// Minimum relative growth above which the hand counts as lifted (evidence 0 at this value).
    static let neutralGrowth = 0.012
    /// Minimum growth range over which the evidence goes from 0 to -1.
    static let growthScale = 0.018
    /// Neutral growth / scale in units of the measured jitter.
    static let jitterNeutral = 2.5
    static let jitterScale = 3.0

    private(set) var baseline: Double?
    private(set) var smoothed: Double?
    private var learnedFrames = 0
    /// Running mean absolute relative deviation from the baseline while writing (≈ MAD for a stable baseline).
    private var deviation = 0.0

    /// Forgets the baseline.
    mutating func reset() { self = HandScaleSignal() }

    /// Palm size in pixels from the three palm edges; nil unless wrist, indexMCP and littleMCP are all present.
    static func palmSize(_ hand: HandObservation, imageSize: Vec2) -> Double? {
        let joints: [HandJoint] = [.wrist, .indexMCP, .littleMCP]
        let pts = joints.compactMap {
            hand.point($0, minConfidence: HandMetrics.minJointConfidence).map { $0 * imageSize }
        }
        guard pts.count == 3 else { return nil }
        let size = (pts[0].distance(to: pts[1]) + pts[0].distance(to: pts[2]) + pts[1].distance(to: pts[2])) / 3
        return size.isFinite && size > 1 ? size : nil
    }

    /// Reads the current palm size (pixels, from `palmSize`) against the baseline.
    mutating func read(palm: Double?) -> HandScaleReading {
        guard let palm, palm > 1 else {
            smoothed = nil
            return HandScaleReading()
        }
        let s = smoothed.map { $0 + 0.5 * (palm - $0) } ?? palm
        smoothed = s
        guard let base = baseline else { return HandScaleReading() }
        var r = HandScaleReading()
        r.ratio = s / base
        r.jitter = deviation
        r.confidence = min(1, Double(learnedFrames) / 15)
        let neutral = max(Self.neutralGrowth, Self.jitterNeutral * deviation)
        let scale = max(Self.growthScale, Self.jitterScale * deviation)
        let growth = r.ratio - 1
        r.evidence = min(max((neutral - growth) / scale, -1), 0.5)
        return r
    }

    /// Updates the baseline (and jitter) from the current smoothed palm size while the pen is confidently down.
    mutating func learn(isDown: Bool, probability: Double) {
        guard isDown, probability >= 0.7, let s = smoothed else { return }
        learnedFrames += 1
        guard let base = baseline else {
            baseline = s
            return
        }
        deviation += 0.1 * (abs(s - base) / base - deviation)
        // Asymmetric tracking ≈ low percentile: follow decreases quickly, increases slowly.
        baseline = base + (s < base ? 0.25 : 0.03) * (s - base)
    }
}
