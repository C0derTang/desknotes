import DeskNotesCore
import Foundation

private struct LegacyInterval: Codable {
    var start: Double
    var end: Double
}

/// Reads labels JSON: `{"intervals": [...], "tips": [...]}` or the older bare `[{"start", "end"}]` array.
func loadLabels(_ path: String) throws -> InkOnsetLabels {
    let data = try Data(contentsOf: URL(fileURLWithPath: path))
    let decoder = JSONDecoder()
    if let labels = try? decoder.decode(InkOnsetLabels.self, from: data) { return labels }
    let intervals = try decoder.decode([LegacyInterval].self, from: data)
    return InkOnsetLabels(intervals: intervals.map { .init(start: $0.start, end: $0.end) })
}

/// Scores a run against labels. `contact_p/r/f1` use a ±`tolerance` frame window (0 = exact frames); when the
/// labels carry tips, `tip_err_median_px` / `tip_err_p95_px` (pixels of the analysis image) cover the frames where
/// the engine has a tip with contact down and a label tip lies within the window (nearest one counts), and
/// `tip_err_frames` counts them. `tips` are the engine's tips in pixel space; `imageSize` scales the labels.
func labelMetrics(
    _ labels: InkOnsetLabels, timestamps: [Double], contactDown: [Bool], tips: [Vec2?], imageSize: Vec2,
    tolerance: Int
) -> [String: Double] {
    let truth = ReplayMetrics.intervalFlags(
        timestamps: timestamps, intervals: labels.intervals.map { (start: $0.start, end: $0.end) })
    let score = ReplayMetrics.toleranceScore(predicted: contactDown, truth: truth, tolerance: tolerance)
    var m: [String: Double] = ["contact_p": score.precision, "contact_r": score.recall, "contact_f1": score.f1]
    guard !labels.tips.isEmpty else { return m }
    var labelTips = [Vec2?](repeating: nil, count: timestamps.count)
    for (tip, frame) in zip(labels.tips, ReplayMetrics.nearestFrames(labels.tips.map(\.t), timestamps: timestamps)) {
        if let frame { labelTips[frame] = Vec2(tip.x, tip.y) * imageSize }
    }
    let errors = ReplayMetrics.labelTipErrors(
        predicted: tips, down: contactDown, labels: labelTips, tolerance: tolerance)
    m["tip_err_frames"] = Double(errors.count)
    if let median = ReplayMetrics.percentile(errors, 0.5) { m["tip_err_median_px"] = median }
    if let p95 = ReplayMetrics.percentile(errors, 0.95) { m["tip_err_p95_px"] = p95 }
    return m
}
