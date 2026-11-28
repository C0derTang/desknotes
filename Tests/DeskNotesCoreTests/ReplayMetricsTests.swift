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
    @Test func toleranceIgnoresFramesAroundTransitions() {
        // Truth down on frames 2...7; the prediction is one frame late on both ends and has a false frame at 11.
        let truth = (0..<12).map { $0 >= 2 && $0 <= 7 }
        let predicted = (0..<12).map { ($0 >= 3 && $0 <= 8) || $0 == 11 }
        let exact = ReplayMetrics.toleranceConfusion(predicted: predicted, truth: truth, tolerance: 0)
        #expect(exact == ReplayMetrics.confusion(predicted: predicted, truth: truth))
        let loose = ReplayMetrics.toleranceConfusion(predicted: predicted, truth: truth, tolerance: 1)
        // Ignored: 1, 2 (start) and 7, 8 (end).
        #expect(loose.truePositives == 4)
        #expect(loose.falseNegatives == 0)
        #expect(loose.falsePositives == 1)
        #expect(loose.trueNegatives == 3)
    }

    @Test func toleranceDoesNotForgiveSparseContact() {
        // Truth down for 10 frames; the engine is down on only 2 of them.
        let truth = (0..<20).map { $0 >= 5 && $0 < 15 }
        let predicted = (0..<20).map { $0 == 9 || $0 == 10 }
        let score = ReplayMetrics.toleranceConfusion(predicted: predicted, truth: truth, tolerance: 2)
        #expect(score.recall < 0.5)
        #expect(score.precision == 1)
    }

    @Test func toleranceDoesNotHideLifts() {
        // Two strokes with a 4-frame lift; the engine stays down through the lift.
        let truth = (0..<30).map { ($0 >= 5 && $0 < 13) || ($0 >= 17 && $0 < 25) }
        let predicted = (0..<30).map { $0 >= 5 && $0 < 25 }
        let score = ReplayMetrics.toleranceConfusion(predicted: predicted, truth: truth, tolerance: 1)
        #expect(score.falsePositives == 2)
        #expect(score.precision < 1)
    }

    @Test func labelTipErrorsCompareAtTheSameTime() {
        let timestamps: [Double] = [0, 1, 2, 3, 4]
        let predicted: [Vec2?] = [Vec2(0, 0), Vec2(10, 0), Vec2(25, 0), nil, Vec2(40, 0)]
        let down = [true, true, true, true, false]
        let labels: [(t: Double, position: Vec2)] = [(1, Vec2(13, 4)), (3, Vec2(30, 0)), (4, Vec2(40, 0))]
        let errors = ReplayMetrics.labelTipErrors(
            predicted: predicted, down: down, timestamps: timestamps, labelTips: labels, maxGap: 2)
        // Frame 0: no label at or before it. Frame 1: exact. Frame 2: interpolated (21.5, 2). Frame 4: up.
        let second: Double = Vec2(3.5, 2).length
        #expect(errors.count == 2)
        #expect(errors.first == 5)
        #expect(abs(errors[1] - second) < 1e-9)
        let tight = ReplayMetrics.labelTipErrors(
            predicted: predicted, down: down, timestamps: timestamps, labelTips: labels, maxGap: 1.5)
        #expect(tight == [5])
    }
}
