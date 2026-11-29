import DeskNotesCore
import Foundation

/// Where an oracle tip came from (reported as `oracleSource` in the signal dump).
enum OracleTipSource: Int {
    /// No tip this frame.
    case none = 0
    /// Interpolated between label tips of the same pen-down interval (or held at its first/last tip).
    case label = 1
    /// Short in-air move between two intervals: interpolated from the last tip of one to the first of the next.
    case bridge = 2
    /// The real detector's tip, which agrees with the nearest label tip.
    case detector = 3
    /// Nearest label tip held for a few frames around an interval (no agreeing detector tip).
    case held = 4
}

/// Label-derived tip track for `--oracle-tips` replay (image space).
///
/// Labels only exist where ink appeared, so the track is built in layers: inside a labeled pen-down interval the tip
/// interpolates between that interval's label tips (held at the first/last one toward the interval's ends); between
/// two intervals at most `bridgeSeconds` apart it interpolates linearly from the end of one to the start of the next
/// (the pen moving in the air between strokes, so hover is represented); elsewhere the caller may use a detector tip
/// that agrees with the nearest label tip within `agreeSeconds`, and otherwise the nearest label tip is held for up to
/// `holdSeconds`.
struct OracleTipTrack {
    /// Longest in-air gap between intervals that is bridged by interpolation, seconds.
    static let bridgeSeconds = 0.6
    /// A detector tip is used when the nearest label tip within this many seconds is within `agreePixels` of it.
    static let agreeSeconds = 0.5
    /// Largest detector-to-label distance (pixels of the analysis image) for the detector tip to count as agreeing.
    static let agreePixels = 45.0
    /// The nearest label tip is held this long outside intervals when no detector tip agrees, seconds.
    static let holdSeconds = 0.1
    /// Slack around interval ends (labels place transitions to within a frame), seconds.
    static let edgeSlack = 0.02

    private struct Span {
        var start: Double
        var end: Double
        var tips: [(t: Double, p: Vec2)]
    }

    private var spans: [Span] = []
    private var allTips: [(t: Double, p: Vec2)] = []

    /// Builds the track from labels (image-space tips).
    init(labels: InkOnsetLabels) {
        allTips = labels.tips.map { (t: $0.t, p: Vec2($0.x, $0.y)) }.sorted { $0.t < $1.t }
        let intervals = labels.intervals.sorted { $0.start < $1.start }
        for interval in intervals {
            let lo = interval.start - Self.edgeSlack
            let hi = interval.end + Self.edgeSlack
            let tips = allTips.filter { $0.t >= lo && $0.t <= hi }
            spans.append(Span(start: interval.start, end: interval.end, tips: tips))
        }
    }

    /// The labeled / bridged tip at `t`, when `t` is inside an interval or a short in-air gap.
    func tip(at t: Double) -> (position: Vec2, source: OracleTipSource)? {
        for (i, span) in spans.enumerated() {
            if t >= span.start - Self.edgeSlack, t <= span.end + Self.edgeSlack, !span.tips.isEmpty {
                return (Self.interpolate(span.tips, at: t), .label)
            }
            guard i + 1 < spans.count, t > span.end, t < spans[i + 1].start else { continue }
            let next = spans[i + 1]
            guard next.start - span.end <= Self.bridgeSeconds, let a = span.tips.last, let b = next.tips.first,
                b.t > a.t
            else { return nil }
            let f = min(max((t - a.t) / (b.t - a.t), 0), 1)
            return (Vec2.lerp(a.p, b.p, f), .bridge)
        }
        return nil
    }

    /// Nearest label tip to `t` within `window` seconds.
    func nearest(to t: Double, within window: Double) -> Vec2? {
        var best: (d: Double, p: Vec2)?
        for tip in allTips {
            let d = abs(tip.t - t)
            if d <= window, d < (best?.d ?? .infinity) { best = (d, tip.p) }
        }
        return best?.p
    }

    private static func interpolate(_ tips: [(t: Double, p: Vec2)], at t: Double) -> Vec2 {
        guard let first = tips.first, let last = tips.last else { return .zero }
        if t <= first.t { return first.p }
        if t >= last.t { return last.p }
        for k in 1..<tips.count where tips[k].t >= t {
            let a = tips[k - 1]
            let b = tips[k]
            let span = b.t - a.t
            let f = span > 0 ? (t - a.t) / span : 0
            return Vec2.lerp(a.p, b.p, f)
        }
        return last.p
    }
}

/// Tip stage for `--oracle-tips`: label-derived tips (see `OracleTipTrack`) instead of the detector's, so the contact
/// stage can be tuned on its own. The real detector still runs every frame; its axis is reused when it agrees.
struct OracleTipDetector: PenTipDetecting {
    var track: OracleTipTrack
    /// The real tip stage (it keeps running, so its temporal state and any shared pen-trace context stay current).
    var detector: any PenTipDetecting

    init(labels: InkOnsetLabels, detector: any PenTipDetecting) {
        track = OracleTipTrack(labels: labels)
        self.detector = detector
    }

    mutating func detect(_ frame: FrameInput, handIndex: Int?) -> PenTipEstimate? {
        let detected = detector.detect(frame, handIndex: handIndex)
        let size = frame.image.size
        let t = frame.timestamp
        func agrees(_ p: Vec2) -> Bool {
            guard let d = detected else { return false }
            return ((d.position - p) * size).length <= OracleTipTrack.agreePixels
        }
        if let oracle = track.tip(at: t) {
            let axis = agrees(oracle.position) ? detected?.axis : nil
            return PenTipEstimate(
                position: oracle.position, confidence: 0.9, source: .imageTrace, axis: axis, handIndex: handIndex)
        }
        if let near = track.nearest(to: t, within: OracleTipTrack.agreeSeconds), let d = detected, agrees(near) {
            var estimate = d
            estimate.handIndex = estimate.handIndex ?? handIndex
            return estimate
        }
        if let held = track.nearest(to: t, within: OracleTipTrack.holdSeconds) {
            return PenTipEstimate(position: held, confidence: 0.9, source: .imageTrace, handIndex: handIndex)
        }
        return nil
    }

    mutating func reset() {
        detector.reset()
    }
}

/// Per-frame CSV for `--dump-signals`: time, labeled down, contact state and every `ContactEstimate.signals` key.
struct SignalDump {
    private var rows: [(t: Double, down: Bool, p: Double, signals: [String: Double], tip: Vec2?)] = []

    /// Records one frame (`tip` in pixel space). With an oracle track, `oracleSource` says where the tip came from.
    mutating func add(time: Double, output: TrackingOutput, tip: Vec2?, oracle: OracleTipTrack?) {
        var signals = output.contact.signals
        if let oracle {
            var source = OracleTipSource.none
            if let o = oracle.tip(at: time) {
                source = o.source
            } else if let p = output.tip?.position {
                let held = oracle.nearest(to: time, within: OracleTipTrack.holdSeconds)
                source = held == p ? .held : .detector
            }
            signals["oracleSource"] = Double(source.rawValue)
        }
        rows.append((time, output.contact.isDown, output.contact.probability, signals, tip))
    }

    /// Writes the CSV; `truth` (labeled pen-down per frame) is optional.
    func write(to path: String, truth: [Bool]?) throws {
        let keys = ContactEstimator.signalKeys + ["tipPath", "oracleSource"]
        var text = "frame,t,label,isDown,p,tipX,tipY," + keys.joined(separator: ",") + "\n"
        for (i, r) in rows.enumerated() {
            let label = truth.map { i < $0.count && $0[i] ? "1" : "0" } ?? ""
            let tipX = r.tip.map { String(format: "%.1f", $0.x) } ?? ""
            let tipY = r.tip.map { String(format: "%.1f", $0.y) } ?? ""
            let values = keys.map { k in r.signals[k].map { String(format: "%.4f", $0) } ?? "" }
            let head = "\(i),\(String(format: "%.4f", r.t)),\(label),\(r.down ? 1 : 0),"
            text += head + String(format: "%.4f", r.p) + ",\(tipX),\(tipY)," + values.joined(separator: ",") + "\n"
        }
        try text.write(toFile: path, atomically: true, encoding: .utf8)
    }
}
