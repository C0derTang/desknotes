import DeskNotesCore
import Foundation

private struct LegacyInterval: Codable {
    var start: Double
    var end: Double
}

/// Reads labels JSON: `{"intervals": [...], "tips": [...]}` (`tips` optional) or the older bare
/// `[{"start", "end"}]` array. Decoding errors of the detected format are thrown as they are.
func loadLabels(_ path: String) throws -> InkOnsetLabels {
    let data = try Data(contentsOf: URL(fileURLWithPath: path))
    let first = data.first { !Set(" \t\r\n".utf8).contains($0) }
    let decoder = JSONDecoder()
    if first == UInt8(ascii: "[") {
        let intervals = try decoder.decode([LegacyInterval].self, from: data)
        return InkOnsetLabels(intervals: intervals.map { .init(start: $0.start, end: $0.end) })
    }
    return try decoder.decode(InkOnsetLabels.self, from: data)
}

/// Scores a run against labels. `contact_p/r/f1` count frames exactly, except that the ±`tolerance` frames around
/// every labeled pen-down start and end are ignored (0 = every frame counts). When the labels carry tips,
/// `tip_err_median_px` / `tip_err_p95_px` (pixels of the analysis image) compare the engine's tip to the label tip at
/// the same timestamp (interpolated between label tips at most 3 frames apart) over frames where the engine has a tip
/// with contact down; `tip_err_frames` counts them. The tolerance does not apply to tips. `tips` are the engine's
/// tips in pixel space; `imageSize` scales the labels.
func labelMetrics(
    _ labels: InkOnsetLabels, timestamps: [Double], contactDown: [Bool], tips: [Vec2?], imageSize: Vec2,
    tolerance: Int
) -> [String: Double] {
    let truth = ReplayMetrics.intervalFlags(
        timestamps: timestamps, intervals: labels.intervals.map { (start: $0.start, end: $0.end) })
    let score = ReplayMetrics.toleranceConfusion(predicted: contactDown, truth: truth, tolerance: tolerance)
    var m: [String: Double] = ["contact_p": score.precision, "contact_r": score.recall, "contact_f1": score.f1]
    guard !labels.tips.isEmpty else { return m }
    let steps = zip(timestamps.dropFirst(), timestamps).map { $0 - $1 }
    let frameTime = ReplayMetrics.percentile(steps, 0.5) ?? (1.0 / 30)
    let labelTips = labels.tips.sorted { $0.t < $1.t }.map { (t: $0.t, position: Vec2($0.x, $0.y) * imageSize) }
    let errors = ReplayMetrics.labelTipErrors(
        predicted: tips, down: contactDown, timestamps: timestamps, labelTips: labelTips, maxGap: 3.5 * frameTime)
    m["tip_err_frames"] = Double(errors.count)
    if let median = ReplayMetrics.percentile(errors, 0.5) { m["tip_err_median_px"] = median }
    if let p95 = ReplayMetrics.percentile(errors, 0.95) { m["tip_err_p95_px"] = p95 }
    return m
}
