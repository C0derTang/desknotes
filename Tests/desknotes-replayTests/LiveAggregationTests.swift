import DeskNotesCore
import Testing

@testable import desknotes_replay

@Suite struct LiveAggregationTests {
    private func output(tip: Bool = false, ink: [InkEvent] = []) -> TrackingOutput {
        let estimate: PenTipEstimate? = tip ? PenTipEstimate(position: .zero, confidence: 1, source: .imageTrace) : nil
        return TrackingOutput(ink: ink, roles: [.idle], tip: estimate)
    }

    @Test func parsesRecord() throws {
        let o = try ReplayOptions.parse(["record", "/tmp/x", "--seconds", "5", "--camera", "desk"])
        #expect(o.command == .record)
        #expect(o.recordingDir == "/tmp/x")
        #expect(o.seconds == 5)
        #expect(o.camera == "desk")
    }

    @Test func parsesLive() throws {
        let o = try ReplayOptions.parse(["live", "--seconds", "8", "--calibration", "c.json", "--json"])
        #expect(o.command == .live)
        #expect(o.calibrationPath == "c.json")
        #expect(o.json)
    }

    @Test func rejectsMissingSeconds() {
        #expect(throws: UsageError.self) { try ReplayOptions.parse(["live"]) }
        #expect(throws: UsageError.self) { try ReplayOptions.parse(["record", "d"]) }
        #expect(throws: UsageError.self) { try ReplayOptions.parse(["record", "--seconds", "3"]) }
        #expect(throws: UsageError.self) { try ReplayOptions.parse(["live", "--seconds", "0"]) }
    }

    @Test func bucketsPerSecond() {
        var agg = SecondAggregator()
        var done: [WindowStats] = []
        let began = InkEvent.began(.zero, time: 0)
        for i in 0..<5 {
            let t = 100.0 + Double(i) * 0.5
            if let w = agg.add(timestamp: t, output: output(tip: i % 2 == 0, ink: i == 1 ? [began] : [])) {
                done.append(w)
            }
        }
        if let last = agg.flush() { done.append(last) }
        #expect(done.count == 3)
        #expect(done[0].frames == 2)
        #expect(done[0].tipFrames == 1)
        #expect(done[0].inkBegan == 1)
        #expect(done[1].frames == 2)
        #expect(done[2].frames == 1)
        #expect(done[2].second == 2)
    }

    @Test func accumulatorCounts() {
        var acc = RunAccumulator()
        acc.add(timestamp: 0, output: output(tip: true, ink: [.began(.zero, time: 0)]))
        acc.add(timestamp: 1, output: output())
        let m = acc.metrics()
        #expect(acc.frames == 2)
        #expect(m["ink_segments"] == 1)
        #expect(m["tip_detect"] == 0.5)
    }
}
