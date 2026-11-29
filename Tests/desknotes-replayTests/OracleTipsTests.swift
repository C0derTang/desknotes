import DeskNotesCore
import Foundation
import Testing

@testable import desknotes_replay

@Suite struct OracleTipsTests {
    /// Two pen-down intervals 0.3 s apart with two label tips each.
    static let labels = InkOnsetLabels(
        intervals: [.init(start: 1.0, end: 1.2), .init(start: 1.5, end: 1.7)],
        tips: [
            .init(t: 1.0, x: 0.10, y: 0.20), .init(t: 1.2, x: 0.20, y: 0.20),
            .init(t: 1.5, x: 0.50, y: 0.40), .init(t: 1.7, x: 0.60, y: 0.40),
        ])

    @Test func interpolatesInsideIntervalsAndBridgesShortGaps() throws {
        let track = OracleTipTrack(labels: Self.labels)
        let inside = try #require(track.tip(at: 1.1))
        let insideError: Double = inside.position.distance(to: Vec2(0.15, 0.20))
        #expect(inside.source == .label)
        #expect(insideError < 1e-9)
        // Halfway through the 0.3 s in-air move from (0.2, 0.2) to (0.5, 0.4).
        let bridge = try #require(track.tip(at: 1.35))
        let bridgeError: Double = bridge.position.distance(to: Vec2(0.35, 0.30))
        #expect(bridge.source == .bridge)
        #expect(bridgeError < 1e-9)
        // Before the first and long after the last interval: no labeled tip.
        #expect(track.tip(at: 0.5) == nil)
        #expect(track.tip(at: 3.0) == nil)
        let held = try #require(track.nearest(to: 1.75, within: OracleTipTrack.holdSeconds))
        let heldError: Double = held.distance(to: Vec2(0.60, 0.40))
        #expect(heldError < 1e-9)
    }

    @Test func gapsLongerThanTheBridgeAreNotInterpolated() {
        var labels = Self.labels
        labels.intervals[1] = .init(start: 3.0, end: 3.2)
        labels.tips[2].t = 3.0
        labels.tips[3].t = 3.2
        let track = OracleTipTrack(labels: labels)
        #expect(track.tip(at: 2.0) == nil)
    }

    @Test func optionsRequireLabelsForOracleTips() throws {
        #expect(throws: UsageError.self) { try ReplayOptions.parse(["recording", "dir", "--oracle-tips"]) }
        let o = try ReplayOptions.parse(
            ["recording", "dir", "--labels", "l.json", "--oracle-tips", "--dump-signals", "s.csv"])
        #expect(o.oracleTips)
        #expect(o.signalsOut == "s.csv")
    }
}
