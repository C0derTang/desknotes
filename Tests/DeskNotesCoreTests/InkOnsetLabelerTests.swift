import DeskNotesTestSupport
import Foundation
import Testing

@testable import DeskNotesCore

@Suite struct InkOnsetLabelerTests {
    /// Acceptance: synthetic writing on paper (ink, pen + hand shadows, optical and motion blur, sensor noise) framed
    /// like a recording; labels vs the renderer's ground truth.
    @Test(arguments: [UInt64(1)])
    func recoversPenDownAndTipsOnPaper(seed: UInt64) throws {
        let frames = InkOnsetScenario.frames(desk: .paper, seed: seed)
        let score = try #require(InkOnsetScenario.score(frames))
        let median = try #require(score.tipMedian)
        let p95 = try #require(score.tipP95)
        print("ink onset paper seed \(seed): F1 \(score.f1) tip median \(median) px p95 \(p95) px n \(score.tipFrames)")
        #expect(score.f1 >= 0.9)
        #expect(median <= 3)
        #expect(p95 <= 6)
        #expect(score.tipFrames >= 40)
        #expect(score.intervals == InkOnsetScenario.strokes.count)
    }

    /// Like the pan/zoom recording: a hand moves over ink that was already there when the recording started.
    @Test func handOverOldInkLabelsNothing() {
        var frames = Scenarios.onePointerPan(from: Vec2(0.3, 0.5), to: Vec2(0.6, 0.45), frames: 30, fps: 30, seed: 4)
        let ink: [[Vec2]] = [[Vec2(0.35, 0.40), Vec2(0.55, 0.42)], [Vec2(0.40, 0.55), Vec2(0.42, 0.62)]]
        for i in frames.indices {
            frames[i].spec.desk = .paper
            frames[i].spec.inkStrokes = ink
        }
        var still = frames[0].spec
        still.hands = []
        let reference = SceneRenderer.render(still).image
        still.inkStrokes = []
        let blank = SceneRenderer.render(still).image
        var labeler = InkOnsetLabeler(reference: reference, blank: blank)
        #expect(labeler.inkPixelCount >= 300)
        for f in frames { labeler.observe(SceneRenderer.render(f.spec).image, timestamp: f.timestamp) }
        let result = labeler.finish()
        #expect(result.labels.intervals.isEmpty)
        #expect(result.onsets.isEmpty)
    }

    @Test func maskKeepsNewLinesAndCancelsStaticOnes() {
        var blankSpec = SceneSpec(desk: .paper, inkStrokes: [[Vec2(0.2, 0.3), Vec2(0.8, 0.3)]], noiseSigma: 1)
        let blank = SceneRenderer.render(blankSpec).image
        blankSpec.inkStrokes.append([Vec2(0.5, 0.5), Vec2(0.5, 0.7)])
        let reference = SceneRenderer.render(blankSpec).image
        let labeler = InkOnsetLabeler(reference: reference, blank: blank)
        let xs = labeler.inkX.map { Double($0) }
        let ys = labeler.inkY.map { Double($0) }
        let onNewLine = zip(xs, ys).filter { abs($0 - 480) <= 3 && $1 >= 355 && $1 <= 505 }.count
        let onStaticLine = ys.filter { abs($0 - 216) <= 4 }.count
        #expect(onNewLine >= 150)
        #expect(onStaticLine == 0)
        #expect(labeler.inkPixelCount == onNewLine)
    }

    @Test func quietFramesSkipTheHandAndMotion() {
        let hand = [false, false, false, false, true, true, false, false, false, false, false]
        let motion = [0, 1, 9, 1, 0, 0, 0, 1, 1, 1, 1.0]
        let q = InkOnsetLabeler.quietFrames(handPresent: hand, motion: motion, margin: 1, maxMotion: 3, count: 2)
        #expect(q.lead == [0, 1])
        #expect(q.tail == [9, 10])
    }

    @Test func medianRejectsOutlierFrames() {
        let a = BGRAImage(width: 1, height: 1, pixels: [10, 20, 30, 255])
        let b = BGRAImage(width: 1, height: 1, pixels: [12, 22, 32, 255])
        let c = BGRAImage(width: 1, height: 1, pixels: [200, 0, 250, 255])
        let m = InkOnsetLabeler.median([a, b, c])!
        #expect(m.pixels == [12, 20, 32, 255])
    }

    @Test func mergeRunsJoinsSmallGaps() {
        let runs = ReplayMetrics.segments([true, true, false, false, true, false, false, false, true])
        let merged = InkOnsetLabeler.mergeRuns(runs, gap: 2)
        #expect(merged == [.init(start: 0, length: 5), .init(start: 8, length: 1)])
    }

    @Test func trackInterpolatesAndExtrapolatesHalfAFrame() {
        let track: [(time: Double, position: Vec2)] = [(0, Vec2(0, 0)), (1, Vec2(6, 0)), (2, Vec2(12, 0))]
        let p = InkOnsetLabeler.Parameters()
        let mid = InkOnsetLabeler.trackPosition(track, at: 1.5, maxSpan: 3, p: p)
        let end = InkOnsetLabeler.trackPosition(track, at: 2.5, maxSpan: 3, p: p)
        let beyond = InkOnsetLabeler.trackPosition(track, at: 3.0, maxSpan: 3, p: p)
        #expect(mid == Vec2(9, 0))
        #expect(end == Vec2(15, 0))
        #expect(beyond == nil)
    }

    @Test func labelsRoundTripAsJSON() throws {
        let labels = InkOnsetLabels(
            intervals: [.init(start: 1.5, end: 2.25)], tips: [.init(t: 1.5, x: 0.25, y: 0.5)])
        let data = try JSONEncoder().encode(labels)
        let back = try JSONDecoder().decode(InkOnsetLabels.self, from: data)
        #expect(back == labels)
    }
}
