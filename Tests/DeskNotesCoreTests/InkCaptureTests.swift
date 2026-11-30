import DeskNotesTestSupport
import Foundation
import Testing

@testable import DeskNotesCore

/// Rendered ink-capture scenes, shared by the tests (rendering dominates their cost).
private enum Scenes {
    struct Rendered: Sendable {
        var scene: InkCaptureScenario.Scene
        var frames: [RenderedScene]
    }

    static func render(_ scene: InkCaptureScenario.Scene) -> Rendered {
        Rendered(scene: scene, frames: scene.frames.map { SceneRenderer.render($0.spec) })
    }

    /// Debug builds use the first 4 strokes of the word (rendering and capture are slow unoptimized).
    #if DEBUG
        static let strokes = 4
    #else
        static let strokes = Int.max
    #endif

    static let still = render(InkCaptureScenario.scene(seed: 1, strokeLimit: strokes))
    static let sliding = render(InkCaptureScenario.scene(seed: 2, slide: Vec2(3, 4), strokeLimit: strokes))

    /// The page knocked (4, 3) px halfway through the word, over `frames` frames, with or without writing.
    static func nudged(frames: Int, writes: Bool) -> Rendered {
        render(
            InkCaptureScenario.scene(
                seed: 1, nudge: Vec2(4, 3), nudgeFrames: frames, writes: writes, strokeLimit: strokes))
    }
}

/// Runs ink capture over a rendered scene with degraded pen readings (tip error 6 px, 40 % of tips missing, pen-down
/// recall 0.6); returns the capture, its updates and per-frame milliseconds.
private func capture(
    _ r: Scenes.Rendered, configuration: InkCapture.Configuration = .init(), seed: UInt64 = 7, frames: Int = .max
) -> (capture: InkCapture, updates: [CapturedInkUpdate], ms: [Double]) {
    let pens = InkCaptureScenario.pens(r.frames, tipNoise: 6, tipDropout: 0.4, downRecall: 0.6, seed: seed)
    var ink = InkCapture(configuration: configuration)
    var updates: [CapturedInkUpdate] = []
    var ms: [Double] = []
    for (i, (f, scene)) in zip(r.scene.frames, r.frames).enumerated() where i < frames {
        let input = FrameInput(timestamp: f.timestamp, image: scene.image, hands: scene.hands)
        let start = DispatchTime.now().uptimeNanoseconds
        if let u = ink.update(input, mapping: InkCaptureScenario.mapping, pen: pens[i]) { updates.append(u) }
        let elapsed = Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000
        ms.append(elapsed)
    }
    return (ink, updates, ms)
}

/// Pen readings with the tips missing in long runs, as when the tracker loses the pen for a couple of seconds: of the
/// frames with a pen, `gap` of every `period` (phase from `seed`) lose the tip; the first `held` frames of each gap
/// keep the last tip, flagged `estimated` (the tracker holding it), the rest have none. Otherwise the standard
/// degradation (tip error 6 px, pen-down recall 0.6).
private func gappyPens(_ r: Scenes.Rendered, seed: UInt64, gap: Int, period: Int, held: Int) -> [InkCapturePen] {
    var pens = InkCaptureScenario.pens(r.frames, tipNoise: 6, tipDropout: 0, downRecall: 0.6, seed: seed)
    var k = Int(seed % UInt64(period))
    var last: Vec2?
    for i in pens.indices where pens[i].tip != nil {
        let inGap = k % period
        k += 1
        if inGap >= gap {
            last = pens[i].tip
            continue
        }
        pens[i].tip = inGap < held ? last : nil
        pens[i].estimated = pens[i].tip != nil
    }
    return pens
}

/// Runs ink capture over a rendered scene with the given pen readings.
private func capture(_ r: Scenes.Rendered, pens: [InkCapturePen]) -> InkCapture {
    var ink = InkCapture()
    for (i, (f, scene)) in zip(r.scene.frames, r.frames).enumerated() {
        let input = FrameInput(timestamp: f.timestamp, image: scene.image, hands: scene.hands)
        _ = ink.update(input, mapping: InkCaptureScenario.mapping, pen: pens[i])
    }
    return ink
}

private func score(_ c: InkCapture, _ r: Scenes.Rendered) -> InkCaptureScenario.Score {
    InkCaptureScenario.score(alpha: c.alpha, width: c.width, height: c.height, scene: r.scene)
}

private func report(_ name: String, _ s: InkCaptureScenario.Score) {
    print(
        "[ink capture] \(name): IoU \(s.iou), true \(s.truePixels) px, captured \(s.capturedPixels) px, false"
            + " \(s.falsePixels) px (\(s.falseShare) of true), on old ink \(s.falseOnOldInk) px")
}

// MARK: - Fakes for the engine test

/// Every hand is a pen grip.
private struct GripRoles: HandRoleClassifying {
    mutating func classify(_ frame: FrameInput) -> [HandRole] { frame.hands.map { _ in .penGrip } }
}

/// Tips and contact from the scene's ground truth, looked up by frame timestamp (index = t × 30).
private final class Truth: @unchecked Sendable {
    let frames: [RenderedScene]
    init(_ frames: [RenderedScene]) { self.frames = frames }
    func scene(_ frame: FrameInput) -> RenderedScene? {
        let i = Int((frame.timestamp * 30).rounded())
        return i < frames.count ? frames[i] : nil
    }
}

private struct TruthTip: PenTipDetecting {
    let truth: Truth
    mutating func detect(_ frame: FrameInput, handIndex: Int?) -> PenTipEstimate? {
        guard let tip = truth.scene(frame)?.trueTip else { return nil }
        return PenTipEstimate(position: tip, confidence: 1, source: .imageTrace, handIndex: handIndex)
    }
}

private struct TruthContact: ContactEstimating {
    let truth: Truth
    mutating func update(_ frame: FrameInput, tip: PenTipEstimate?) -> ContactEstimate {
        let down = truth.scene(frame)?.penTouching ?? false
        return ContactEstimate(probability: down ? 0.9 : 0.1, isDown: down)
    }
    mutating func reset() {}
}

private struct NoGestures: GestureRecognizing {
    mutating func update(_ frame: FrameInput, roles: [HandRole], mapping: any DeskMapping) -> [NavigationEvent] { [] }
    mutating func reset() {}
}

@Suite struct InkCaptureTests {
    /// Acceptance: ruled paper, hand and pen shadows, pre-existing writing (a dash inside the pen's track) and a mark
    /// hidden under the other hand from the first frame; degraded tips and pen-down. New-ink mask vs ground truth in
    /// desk space.
    @Test func capturesOnlyTheNewInk() throws {
        let r = Scenes.still
        let s = score(capture(r).capture, r)
        report("still page", s)
        #expect(s.iou >= 0.7)
        #expect(s.falseShare < 0.05)
        #expect(s.falseOnOldInk <= s.truePixels / 50)
    }

    /// Acceptance: the page slides (3, 4) px under the hand while the word is written; the ink lands where it was
    /// written on the page at rest, and the drift is tracked to within a pixel.
    @Test func followsThePageSliding() throws {
        let r = Scenes.sliding
        let c = capture(r).capture
        let s = score(c, r)
        report("sliding page", s)
        // The slide in raster pixels at the word.
        let size = Vec2(960, 720)
        let word = Vec2(350, 345)
        let a = InkCaptureScenario.mapping.deskPoint(fromImage: word / size)
        let b = InkCaptureScenario.mapping.deskPoint(fromImage: (word + Vec2(3, 4)) / size)
        let raster = Vec2(Double(c.width), Double(c.height))
        let expected = (b - a) * raster
        let driftError = c.drift.distance(to: expected)
        print("[ink capture] drift \(c.drift) expected \(expected)")
        #expect(s.iou >= 0.7)
        #expect(s.falseShare < 0.05)
        #expect(s.falseOnOldInk <= s.truePixels / 50)
        #expect(driftError < 1)
    }

    /// Acceptance: the page is knocked (4, 3) px in 1 or 5 frames halfway through the word; the drift follows it before
    /// the frame is judged, so the word stays whole and nothing old is captured.
    @Test(arguments: [1, 5])
    func survivesANudgedPage(frames: Int) throws {
        let r = Scenes.nudged(frames: frames, writes: true)
        let s = score(capture(r).capture, r)
        report("nudged over \(frames) frame(s)", s)
        #expect(s.iou >= 0.7)
        #expect(s.falseShare < 0.05)
        #expect(s.falseOnOldInk <= s.truePixels / 50)
    }

    /// Acceptance: the same nudge with the pen only going through the motions (no new ink): old ink, rules and the
    /// margin seen a few pixels off must not become ink (under 1 % of the word's area).
    @Test(arguments: [1, 5])
    func capturesNothingWhenANudgedPageHasNoNewInk(frames: Int) throws {
        let r = Scenes.nudged(frames: frames, writes: false)
        let s = score(capture(r).capture, r)
        report("nudged over \(frames) frame(s), no ink", s)
        #expect(s.capturedPixels * 100 < s.truePixels)
    }

    /// Acceptance (#78): 40 % of the tips missing in long runs (60 of every 150 pen frames, longer than the corridor
    /// takes to widen; each gap starts with a few held tips): the corridor follows the grip across the gaps, widening
    /// as the estimate ages, so the word stays whole, and the widened nib and pen exclusions keep the pen's own lines
    /// out. (Debug builds run one seed on the shorter word: 36 of 90 frames.)
    @Test(arguments: gapSeeds)
    func bridgesLongTipGaps(seed: UInt64) throws {
        let r = Scenes.still
        let pens = gappyPens(r, seed: seed, gap: Self.gapPeriod * 2 / 5, period: Self.gapPeriod, held: 4)
        let penFrames = r.frames.indices.filter { r.frames[$0].trueTip != nil }
        let missing = penFrames.filter { pens[$0].tip == nil || pens[$0].estimated }.count
        let s = score(capture(r, pens: pens), r)
        report("tips missing in long runs, seed \(seed) (\(missing) of \(penFrames.count) pen frames)", s)
        #expect(s.iou >= 0.7)
        #expect(s.falseShare < 0.05)
        #expect(s.falseOnOldInk == 0)
    }

    #if DEBUG
        /// The 4-stroke debug word has 90 pen frames: one 36-frame gap.
        static let gapSeeds: [UInt64] = [40]
        static let gapPeriod = 90
    #else
        static let gapSeeds: [UInt64] = [40, 90]
        static let gapPeriod = 150
    #endif

    #if !DEBUG
        /// Release only (rendering is slow in debug): more seeds, still, sliding and nudged, at the standard
        /// degradation.
        @Test(arguments: [UInt64(3), 4, 5])
        func holdsAcrossSeeds(seed: UInt64) throws {
            for slide in [Vec2.zero, Vec2(3, 4)] {
                let r = Scenes.render(InkCaptureScenario.scene(seed: seed, slide: slide))
                let s = score(capture(r, seed: seed &+ 11).capture, r)
                report("seed \(seed) slide \(slide)", s)
                #expect(s.iou >= 0.7)
                #expect(s.falseShare < 0.05)
                #expect(s.falseOnOldInk <= s.truePixels / 50)
            }
            for writes in [true, false] {
                let scene = InkCaptureScenario.scene(seed: seed, nudge: Vec2(4, 3), writes: writes)
                let r = Scenes.render(scene)
                let s = score(capture(r, seed: seed &+ 11).capture, r)
                report("seed \(seed) nudged, writes \(writes)", s)
                if writes {
                    #expect(s.iou >= 0.7)
                    #expect(s.falseOnOldInk <= s.truePixels / 50)
                } else {
                    #expect(s.capturedPixels * 100 < s.truePixels)
                }
            }
        }

        /// Release only: a 10 × 8 px knock in one frame (beyond the fine tracker; found by the coarse search).
        @Test func survivesALargeKnock() throws {
            for writes in [true, false] {
                let scene = InkCaptureScenario.scene(seed: 1, nudge: Vec2(10, 8), writes: writes)
                let r = Scenes.render(scene)
                let s = score(capture(r).capture, r)
                report("knocked 10 x 8 px, writes \(writes)", s)
                if writes {
                    #expect(s.iou >= 0.7)
                    #expect(s.falseShare < 0.05)
                } else {
                    #expect(s.capturedPixels * 100 < s.truePixels)
                }
            }
        }

        /// Release only: after the word the pen is put away and another hand rests over its last letters for 120
        /// frames (4 s, far longer than the ink-delay window counts) before leaving: the ink it uncovers still counts
        /// as fresh (hidden frames are not readings), so the word stays as whole as without the hand.
        @Test func keepsInkUncoveredLate() throws {
            let r = Scenes.render(InkCaptureScenario.scene(seed: 1, coverFrames: 120))
            let s = score(capture(r).capture, r)
            let plain = score(capture(Scenes.still).capture, Scenes.still)
            report("hand over the last letters for 120 frames", s)
            let loss = plain.iou - s.iou
            #expect(s.iou >= 0.7)
            #expect(loss < 0.02)
            #expect(s.falseShare < 0.05)
        }

        /// Release only: faint ink (opacity 0.5 instead of 0.92: a light pen, a half-blurred stroke) is still mostly
        /// captured, and nothing else is.
        @Test func capturesFaintInk() throws {
            let r = Scenes.render(InkCaptureScenario.scene(seed: 2, inkOpacity: 0.5))
            let s = score(capture(r).capture, r)
            report("faint ink (opacity 0.5)", s)
            #expect(s.iou >= 0.45)
            #expect(s.falseShare < 0.05)
            #expect(s.falseOnOldInk <= s.truePixels / 50)
        }
    #endif

    /// Without a tip track nothing is captured: ink appearing where the pen never went is not writing.
    @Test func capturesNothingAwayFromThePen() throws {
        let r = Scenes.still
        var ink = InkCapture()
        for (f, scene) in zip(r.scene.frames, r.frames) {
            // Hands still hide the page; only the tip track is missing.
            let input = FrameInput(timestamp: f.timestamp, image: scene.image, hands: scene.hands)
            _ = ink.update(input, mapping: InkCaptureScenario.mapping, pen: InkCapturePen(tip: nil, down: false))
        }
        #expect(ink.inkPixelCount == 0)
    }

    /// Same frames in, same ink out; the updates rebuild the capture's raster in a canvas layer. (Debug builds compare
    /// the first 60 frames only: capture is slow unoptimized.)
    @Test func isDeterministicAndUpdatesRebuildTheRaster() throws {
        let r = Scenes.still
        #if DEBUG
            let frames = 60
        #else
            let frames = Int.max
        #endif
        let a = capture(r, frames: frames)
        let b = capture(r, frames: frames)
        #expect(a.capture.alpha == b.capture.alpha)
        #expect(a.updates == b.updates)
        #expect(a.capture.drift == b.capture.drift)
        var layer = CapturedInkLayer(canvasMin: .zero, canvasMax: Vec2(800, 600))
        for u in a.updates { layer.apply(u) }
        #expect(layer.width == a.capture.width)
        #expect(layer.alpha == a.capture.alpha)
        #expect(layer.inkPixelCount == a.capture.inkPixelCount)
    }

    /// Through the engine: capture runs when configured, reports a "capture" timing and credits captured ink to the
    /// strokes the engine drew (ground-truth tips and contact).
    @Test func engineRunsCaptureAndCreditsStrokes() throws {
        let r = Scenes.still
        let truth = Truth(r.frames)
        var config = TrackingEngine.Configuration()
        config.inkCapture = InkCapture.Configuration()
        var engine = TrackingEngine(
            roles: GripRoles(), tip: TruthTip(truth: truth), contact: TruthContact(truth: truth),
            gestures: NoGestures(), mapping: InkCaptureScenario.mapping, configuration: config)
        var layer = CapturedInkLayer(canvasMin: .zero, canvasMax: Vec2(800, 600))
        var credits: [Int: Int] = [:]
        var strokes = 0
        var timed = 0
        for (f, scene) in zip(r.scene.frames, r.frames) {
            let out = engine.process(FrameInput(timestamp: f.timestamp, image: scene.image, hands: scene.hands))
            for event in out.ink {
                if case .began = event { strokes += 1 }
            }
            if out.timings["capture"] != nil { timed += 1 }
            if let u = out.capturedInk {
                layer.apply(u)
                for (k, n) in u.strokeCredits { credits[k, default: 0] += n }
            }
        }
        let s = InkCaptureScenario.score(alpha: layer.alpha, width: layer.width, height: layer.height, scene: r.scene)
        report("engine", s)
        let strokeCount = min(Scenes.strokes, InkCaptureScenario.strokesPx.count)
        let creditedStrokes = credits.filter { $0.value >= 6 }.count
        let minimumCredited = strokeCount - 2
        #expect(timed == r.frames.count)
        #expect(s.iou >= 0.7)
        #expect(strokes == strokeCount)
        // Every credited ordinal is a stroke the engine began, and most strokes got their ink.
        #expect(credits.keys.allSatisfy { $0 >= 0 && $0 < strokes })
        #expect(creditedStrokes >= minimumCredited)
    }

    #if !DEBUG
        /// Release only: per-frame cost of capture on the synthetic writing (the Core budget is < 8 ms for the whole
        /// pipeline at p95). Default ceiling is 5× the budget so machine load does not fail the gate; strict under
        /// DESKNOTES_PERF_STRICT=1.
        @Test func perFrameCostIsWithinBudget() throws {
            let times = capture(Scenes.still).ms.sorted()
            let mean: Double = times.reduce(0, +) / Double(times.count)
            let p95: Double = times[times.count * 95 / 100]
            let worst: Double = times.last ?? 0
            print(
                String(format: "[ink capture] per-frame cost: mean %.2f ms, p95 %.2f ms, max %.2f ms", mean, p95, worst)
            )
            let budget = 3.0
            let ceiling = budget * 5
            #expect(p95 < ceiling)
            if ProcessInfo.processInfo.environment["DESKNOTES_PERF_STRICT"] == "1" {
                #expect(p95 <= budget)
            }
        }
    #endif

    /// SVG export of a captured layer: one path per opacity level, pixel runs as rectangles in canvas space.
    @Test func exportsCapturedInkAsSVGRuns() throws {
        var layer = CapturedInkLayer(canvasMin: Vec2(0, 0), canvasMax: Vec2(80, 60))
        var alpha = [UInt8](repeating: 0, count: 8 * 6)
        for x in 2..<6 { alpha[3 * 8 + x] = 255 }
        alpha[1 * 8 + 1] = 60
        let tile = CapturedInkTile(x: 0, y: 0, width: 8, height: 6, alpha: alpha)
        layer.apply(CapturedInkUpdate(rasterWidth: 8, rasterHeight: 6, tiles: [tile]))
        #expect(layer.inkPixelCount == 5)
        let svg = SVGExport.svg(for: CanvasDocument(), size: Vec2(80, 60), ink: layer)
        let paths = svg.components(separatedBy: "<path ").count - 1
        #expect(paths == 2)
        // The 4-pixel run at row 3 is one 40 × 10 rectangle.
        #expect(svg.contains("M20 30h40v10h-40z"))
    }
}
