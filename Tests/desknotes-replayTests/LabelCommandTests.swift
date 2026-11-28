import DeskNotesCore
import Foundation
import Testing

@testable import desknotes_replay

@Suite struct LabelCommandTests {
    private func write(_ text: String) throws -> String {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("labels-\(UUID().uuidString).json")
        try Data(text.utf8).write(to: url)
        return url.path
    }

    @Test func parsesLabelCommand() throws {
        let o = try ReplayOptions.parse(["label", "/tmp/rec", "--out", "l.json", "--dump", "/tmp/d", "--json"])
        #expect(o.command == .label)
        #expect(o.recordingDir == "/tmp/rec")
        #expect(o.labelsOut == "l.json")
        #expect(o.labelDumpDir == "/tmp/d")
        #expect(o.json)
        #expect(throws: UsageError.self) { try ReplayOptions.parse(["label"]) }
    }

    @Test func parsesLabelTolerance() throws {
        let o = try ReplayOptions.parse(["recording", "/tmp/rec", "--labels", "l.json", "--label-tolerance", "0"])
        #expect(o.labelTolerance == 0)
        #expect(try ReplayOptions.parse(["recording", "/tmp/rec"]).labelTolerance == 1)
        #expect(throws: UsageError.self) { try ReplayOptions.parse(["recording", "d", "--label-tolerance", "-1"]) }
    }

    @Test func parsesRedetectWithLabels() throws {
        let o = try ReplayOptions.parse([
            "recording", "/tmp/rec", "--redetect", "--labels", "l.json", "--label-tolerance", "1",
        ])
        #expect(o.redetect)
        #expect(o.labels == "l.json")
        #expect(o.labelTolerance == 1)
    }

    @Test func loadsBothLabelFormats() throws {
        let legacy = try loadLabels(try write(#"[{"start": 1.0, "end": 2.0}]"#))
        #expect(legacy.intervals == [.init(start: 1, end: 2)])
        #expect(legacy.tips.isEmpty)
        let current = try loadLabels(
            try write(#"{"intervals": [{"start": 1.0, "end": 2.0}], "tips": [{"t": 1.5, "x": 0.5, "y": 0.25}]}"#))
        #expect(current.tips == [.init(t: 1.5, x: 0.5, y: 0.25)])
        let noTips = try loadLabels(try write(#" {"intervals": [{"start": 3.0, "end": 4.0}]}"#))
        #expect(noTips.intervals == [.init(start: 3, end: 4)])
        #expect(noTips.tips.isEmpty)
        #expect(throws: DecodingError.self) { try loadLabels(try write(#"{"nope": 1}"#)) }
        #expect(throws: DecodingError.self) { try loadLabels(try write(#"[{"start": 1.0}]"#)) }
    }

    @Test func scoresContactAndTipsAgainstLabels() {
        let timestamps = (0..<8).map { Double($0) / 30 }
        let labels = InkOnsetLabels(
            intervals: [.init(start: timestamps[1], end: timestamps[5])],
            tips: [.init(t: timestamps[2], x: 0.5, y: 0.5), .init(t: timestamps[4], x: 0.5, y: 0.6)])
        let down = [false, false, true, true, true, false, false, false]
        let tips: [Vec2?] = [nil, nil, Vec2(483, 364), Vec2(480, 396), Vec2(480, 432), nil, nil, nil]
        let size = Vec2(960, 720)
        let exact = labelMetrics(
            labels, timestamps: timestamps, contactDown: down, tips: tips, imageSize: size, tolerance: 0)
        let threeFifths: Double = 0.6
        #expect(exact["contact_p"] == 1)
        #expect(abs(exact["contact_r"]! - threeFifths) < 1e-9)
        // Frame 3 is interpolated between the label tips at frames 2 and 4: (480, 396).
        #expect(exact["tip_err_frames"] == 3)
        #expect(exact["tip_err_median_px"] == 0)
        let loose = labelMetrics(
            labels, timestamps: timestamps, contactDown: down, tips: tips, imageSize: size, tolerance: 1)
        #expect(loose["contact_r"] == 1)
        #expect(loose["tip_err_frames"] == 3)
        let intervalsOnly = labelMetrics(
            InkOnsetLabels(intervals: labels.intervals), timestamps: timestamps, contactDown: down, tips: tips,
            imageSize: size, tolerance: 0)
        #expect(intervalsOnly["tip_err_frames"] == nil)
    }
}
