import Testing

@testable import DeskNotesCore

@Suite struct ReplayMetricsTests {
    @Test func segmentsFindMaximalRuns() {
        let flags = [false, true, true, false, true, true, true]
        let found = ReplayMetrics.segments(flags)
        #expect(found == [.init(start: 1, length: 2), .init(start: 4, length: 3)])
        #expect(ReplayMetrics.segments([]).isEmpty)
        #expect(ReplayMetrics.segments([false, false]).isEmpty)
    }

    @Test func flickerCountsShortRunsOnly() {
        let flags = [true, false, true, true, false, true, true, true, false]
        #expect(ReplayMetrics.flickerCount(flags) == 2)
        #expect(ReplayMetrics.flickerCount(flags, minLength: 2) == 1)
    }

    @Test func confusionKnownInputs() {
        let predicted = [true, true, false, false, true]
        let truth = [true, false, false, true, true]
        let c = ReplayMetrics.confusion(predicted: predicted, truth: truth)
        #expect(c.truePositives == 2)
        #expect(c.falsePositives == 1)
        #expect(c.falseNegatives == 1)
        #expect(c.trueNegatives == 1)
        let twoThirds: Double = 2.0 / 3.0
        #expect(abs(c.precision - twoThirds) < 1e-9)
        #expect(abs(c.recall - twoThirds) < 1e-9)
        #expect(abs(c.f1 - twoThirds) < 1e-9)
    }

    @Test func confusionDegenerateCasesAreZero() {
        let c = ReplayMetrics.confusion(predicted: [false, false], truth: [false, false])
        #expect(c.precision == 0)
        #expect(c.recall == 0)
        #expect(c.f1 == 0)
    }

    @Test func percentileInterpolates() {
        let values: [Double] = [4, 1, 3, 2]
        #expect(ReplayMetrics.percentile(values, 0.5) == 2.5)
        #expect(ReplayMetrics.percentile(values, 0) == 1)
        #expect(ReplayMetrics.percentile(values, 1) == 4)
        #expect(ReplayMetrics.percentile([], 0.5) == nil)
    }

    @Test func tipErrorStatsCountMisses() {
        let errors: [Double?] = [1, 2, nil, 3, nil]
        let stats = ReplayMetrics.tipErrorStats(errors)
        #expect(stats.truthFrames == 5)
        #expect(stats.detectedFrames == 3)
        #expect(abs(stats.detectionRate - 0.6) < 1e-9)
        #expect(stats.median == 2)
        let empty = ReplayMetrics.tipErrorStats([])
        #expect(empty.detectionRate == 0)
        #expect(empty.median == nil)
    }

    @Test func latenciesMeasureDelayAndMisses() {
        let truth = [false, true, true, true, true, false, false, true, true, false]
        let predicted = [false, false, true, true, true, true, true, false, false, false]
        let l = ReplayMetrics.latencies(predicted: predicted, truth: truth)
        #expect(l.began == [1])
        #expect(l.ended == [2, 0])
        #expect(l.missed == 1)
    }

    @Test func intervalFlagsAreInclusive() {
        let flags = ReplayMetrics.intervalFlags(
            timestamps: [0, 0.5, 1, 1.5, 2], intervals: [(start: 0.5, end: 1), (start: 2, end: 3)])
        #expect(flags == [false, true, true, false, true])
    }

    @Test func navigationTotalsSumPansAndMultiplyZooms() {
        let events: [NavigationEvent] = [
            .pan(delta: Vec2(0.1, 0)), .zoom(scale: 1.1, anchor: Vec2(0.5, 0.5)), .pan(delta: Vec2(0.05, -0.02)),
            .zoom(scale: 1.2, anchor: Vec2(0.5, 0.5)), .ended,
        ]
        let totals = ReplayMetrics.navigationTotals(events)
        let expectedZoom: Double = 1.1 * 1.2
        #expect(abs(totals.pan.x - 0.15) < 1e-9)
        #expect(abs(totals.pan.y + 0.02) < 1e-9)
        #expect(abs(totals.zoom - expectedZoom) < 1e-9)
    }
}

@Suite struct ReplayMetricsLabelTests {
    @Test func toleranceScoreAcceptsNearbyFrames() {
        let truth = [false, false, true, true, true, false, false, false]
        let predicted = [false, false, false, true, true, true, false, true]
        let exact = ReplayMetrics.toleranceScore(predicted: predicted, truth: truth, tolerance: 0)
        let loose = ReplayMetrics.toleranceScore(predicted: predicted, truth: truth, tolerance: 1)
        let half: Double = 0.5
        let twoThirds: Double = 2.0 / 3.0
        #expect(abs(exact.precision - half) < 1e-9)
        #expect(abs(exact.recall - twoThirds) < 1e-9)
        let looseP: Double = 0.75
        #expect(abs(loose.precision - looseP) < 1e-9)
        #expect(loose.recall == 1)
    }

    @Test func toleranceScoreMatchesConfusionAtZero() {
        let truth = [true, false, true, true, false]
        let predicted = [true, true, false, true, false]
        let c = ReplayMetrics.confusion(predicted: predicted, truth: truth)
        let s = ReplayMetrics.toleranceScore(predicted: predicted, truth: truth, tolerance: 0)
        #expect(abs(s.f1 - c.f1) < 1e-12)
        let empty = ReplayMetrics.toleranceScore(predicted: [], truth: [], tolerance: 2)
        #expect(empty.f1 == 0)
    }

    @Test func labelTipErrorsUseNearestLabelInWindow() {
        let predicted: [Vec2?] = [Vec2(0, 0), Vec2(10, 0), nil, Vec2(30, 0)]
        let down = [true, true, true, false]
        let labels: [Vec2?] = [nil, Vec2(13, 4), Vec2(20, 0), Vec2(30, 0)]
        let exact = ReplayMetrics.labelTipErrors(predicted: predicted, down: down, labels: labels, tolerance: 0)
        #expect(exact == [5])
        let loose = ReplayMetrics.labelTipErrors(predicted: predicted, down: down, labels: labels, tolerance: 1)
        let first: Double = Vec2(13, 4).length
        #expect(loose == [first, 5])
    }

    @Test func nearestFramesSnapsWithinHalfAFrame() {
        let ts: [Double] = [10, 10.1, 10.2, 10.3]
        let frames = ReplayMetrics.nearestFrames([10.04, 10.16, 10.31, 10.5, 9.0], timestamps: ts)
        #expect(frames == [0, 2, 3, nil, nil])
    }
}
