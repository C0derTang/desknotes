import DeskNotesTestSupport
import Foundation
import Testing

@testable import DeskNotesCore

#if !DEBUG
    /// Release only (rendering and capture are slow unoptimized): page motion the page registration must survive, on
    /// seeds and pen readings other than the main tests'.
    @Suite struct InkCaptureProbeTests {
        /// One page-motion probe.
        struct Probe: Sendable, CustomStringConvertible {
            var name: String
            var seed: UInt64
            var nudge = Vec2.zero
            var nudgeAt = 0.5
            var nudgeFrames = 1
            var returnAfter: Int?
            var wobble = Vec2.zero
            var slide = Vec2.zero
            /// Every `stride`-th frame only (2: a 15 fps camera), at the frames' own timestamps.
            var stride = 1
            /// Page texture other than the scene's lined paper, and no earlier writing on it.
            var desk: DeskTexture?
            var fresh = false
            /// Every frame at the same timestamp (a camera that repeats timestamps).
            var frozenClock = false

            var description: String { "\(name) seed \(seed)" }

            func scene(writes: Bool) -> InkCaptureScenario.Scene {
                var s = InkCaptureScenario.scene(
                    seed: seed, slide: slide, nudge: nudge, nudgeFrames: nudgeFrames, nudgeAt: nudgeAt,
                    returnAfter: returnAfter, wobble: wobble, writes: writes)
                for i in s.frames.indices {
                    if let desk { s.frames[i].spec.desk = desk }
                    if frozenClock { s.frames[i].timestamp = 0 }
                    guard fresh else { continue }
                    s.frames[i].spec.inkStrokes = Array(s.frames[i].spec.inkStrokes.dropFirst(s.oldInk.count))
                }
                if fresh { s.oldInk = [] }
                if stride > 1 {
                    s.frames = Swift.stride(from: 0, to: s.frames.count, by: stride).map { s.frames[$0] }
                }
                return s
            }
        }

        struct Result {
            var score: InkCaptureScenario.Score
            var drift: Vec2
            var trueDrift: Vec2
        }

        /// Runs capture over the probe's scene with degraded pens (tip error 6 px, 40 % missing, recall 0.6) seeded
        /// apart from the scene.
        static func run(_ probe: Probe, writes: Bool) -> Result {
            let scene = probe.scene(writes: writes)
            let frames = scene.frames.map { SceneRenderer.render($0.spec) }
            let pens = InkCaptureScenario.pens(
                frames, tipNoise: 6, tipDropout: 0.4, downRecall: 0.6, seed: probe.seed &* 13 &+ 5)
            var ink = InkCapture()
            for (i, (f, r)) in zip(scene.frames, frames).enumerated() {
                let input = FrameInput(timestamp: f.timestamp, image: r.image, hands: r.hands)
                _ = ink.update(input, mapping: InkCaptureScenario.mapping, pen: pens[i])
            }
            let s = InkCaptureScenario.score(alpha: ink.alpha, width: ink.width, height: ink.height, scene: scene)
            // The final page offset in raster pixels at the word.
            let size = Vec2(960, 720)
            let word = Vec2(350, 345)
            let a = InkCaptureScenario.mapping.deskPoint(fromImage: word / size)
            let b = InkCaptureScenario.mapping.deskPoint(fromImage: (word + (scene.offsets.last ?? .zero)) / size)
            let raster = Vec2(Double(ink.width), Double(ink.height))
            return Result(score: s, drift: ink.drift, trueDrift: (b - a) * raster)
        }

        /// Hover-only and writing runs of `probe` against the acceptance bounds: hover-only captures under 1 % of the
        /// word's area; writing IoU ≥ 0.7, false area under 5 % and at most 2 % on old ink.
        static func measure(_ probe: Probe) -> (hover: InkCaptureScenario.Score, writing: InkCaptureScenario.Score) {
            let hover = run(probe, writes: false)
            let written = run(probe, writes: true)
            let h = hover.score
            let w = written.score
            print(
                String(
                    format: "[ink probe] %@: hover %d px (old %d), drift (%.1f, %.1f) / true (%.1f, %.1f); writing IoU"
                        + " %.3f, false %d (old %d), drift (%.1f, %.1f)", probe.description, h.capturedPixels,
                    h.falseOnOldInk, hover.drift.x, hover.drift.y, hover.trueDrift.x, hover.trueDrift.y, w.iou,
                    w.falsePixels, w.falseOnOldInk, written.drift.x, written.drift.y))
            return (h, w)
        }

        static func passes(_ h: InkCaptureScenario.Score, _ w: InkCaptureScenario.Score) -> Bool {
            let hoverOK = h.capturedPixels * 100 < h.truePixels
            let writingOK = w.iou >= 0.7 && w.falseShare < 0.05
            return hoverOK && writingOK && w.falseOnOldInk <= w.truePixels / 50
        }

        static func check(_ probe: Probe) {
            let (h, w) = measure(probe)
            #expect(h.capturedPixels * 100 < h.truePixels)
            #expect(w.iou >= 0.7)
            #expect(w.falseShare < 0.05)
            #expect(w.falseOnOldInk <= w.truePixels / 50)
        }

        static let probes: [Probe] = [
            Probe(name: "(4, 3) nudge at 50%", seed: 6, nudge: Vec2(4, 3)),
            Probe(name: "(4, 3) nudge at 50%", seed: 9, nudge: Vec2(4, 3)),
            Probe(name: "(5, 4) nudge at 30%", seed: 6, nudge: Vec2(5, 4), nudgeAt: 0.3),
            Probe(name: "(5, 4) nudge at 70%", seed: 6, nudge: Vec2(5, 4), nudgeAt: 0.7),
            Probe(name: "(6, 5) knock and return", seed: 9, nudge: Vec2(6, 5), nudgeAt: 0.4, returnAfter: 40),
            Probe(name: "±1 px wobble every 4 frames", seed: 8, wobble: Vec2(1, 1)),
            Probe(name: "(-11, -9) knock", seed: 7, nudge: Vec2(-11, -9)),
            Probe(name: "(-14, -12) knock", seed: 7, nudge: Vec2(-14, -12)),
            Probe(name: "(-15, -13) knock", seed: 61, nudge: Vec2(-15, -13)),
            Probe(name: "(8, 6) slide", seed: 38, slide: Vec2(8, 6)),
            Probe(name: "(-6, 8) slide", seed: 40, slide: Vec2(-6, 8)),
        ]

        @Test(arguments: probes)
        func survivesPageMotion(_ probe: Probe) {
            Self.check(probe)
        }

        /// A knock just past the coarse search (about (−22, −20) raster pixels): the writing run is gated; with the pen
        /// only hovering, the false ink is reported, not gated (it is out of reach; only knocks inside it are).
        @Test(arguments: [UInt64(60), 14])
        func knockPastTheSearch(seed: UInt64) {
            let probe = Probe(name: "(-18, -16) knock", seed: seed, nudge: Vec2(-18, -16))
            let written = Self.run(probe, writes: true).score
            let hover = Self.run(probe, writes: false).score
            print("[ink probe] \(probe.description): hover \(hover.capturedPixels) px; writing IoU \(written.iou)")
            #expect(written.iou >= 0.7)
            #expect(written.falseShare < 0.05)
            #expect(hover.falseOnOldInk <= hover.truePixels / 50)
        }

        /// A floor on a known loss, not proof that 15 fps holds: at 15 fps (every other frame) still pages fall well
        /// below `development`, and (4, 3) knocks did on other seeds (300–319: 0.739 against 0.756). Capture is locked
        /// at 30 fps; a follow-up. Seeds 400–409 were fixed before anyone ran them, and all ten count; later
        /// changes were compared on them too. Mean IoU at 15 fps when measured (713c001), gated at that mean minus 0.02
        /// per case:
        /// - still: 0.720 (`development` 0.757; 30 fps 0.760), worst seed 402 at 0.641 (`development`'s worst 0.753).
        /// - (4, 3) knock: 0.755 (`development` 0.754; 30 fps 0.762), worst seed 409 at 0.748 (`development`'s worst
        ///   0.748).
        @Test(arguments: [
            (name: "still", nudge: Vec2.zero, floor: 0.700), (name: "(4, 3) knock", nudge: Vec2(4, 3), floor: 0.735),
        ])
        func boundsKnownLossAt15fps(name: String, nudge: Vec2, floor: Double) {
            let seeds = UInt64(400)...409
            var total = 0.0
            for seed in seeds {
                let score = Self.run(Probe(name: name, seed: seed, nudge: nudge, stride: 2), writes: true).score
                print(String(format: "[ink probe] 15 fps %@ seed %d: writing IoU %.4f", name, Int(seed), score.iou))
                total += score.iou
            }
            let mean = total / Double(seeds.count)
            print(String(format: "[ink probe] 15 fps %@: mean writing IoU %.4f (floor %.3f)", name, mean, floor))
            #expect(mean >= floor)
        }

        /// Blank pages without earlier writing, knocked or sliding a little: nothing but the fresh word can register
        /// them, and a doubt that nothing ever checks again must not keep capture off (these runs captured 35–295 px
        /// before that was bounded; `development` about 1450).
        @Test(arguments: [
            Probe(name: "(4, 3) knock at 15%", seed: 2026, nudge: Vec2(4, 3), nudgeAt: 0.15),
            Probe(name: "(4, 3) knock at 15%", seed: 2033, nudge: Vec2(4, 3), nudgeAt: 0.15),
            Probe(name: "(4, 3) knock at 15%", seed: 2034, nudge: Vec2(4, 3), nudgeAt: 0.15),
            Probe(name: "(4, 3) knock at 50%", seed: 2047, nudge: Vec2(4, 3)),
            Probe(name: "(3, 4) slide", seed: 2060, slide: Vec2(3, 4)),
        ])
        func freshBlankPageKeepsCapturing(_ probe: Probe) {
            var p = probe
            p.desk = .paper
            p.fresh = true
            let s = Self.run(p, writes: true).score
            print("[ink probe] blank \(p.description): \(s.capturedPixels) px, writing IoU \(s.iou)")
            #expect(s.capturedPixels >= 1000)
        }

        /// A blank page knocked halfway through its first word: the half already written registers the rest.
        @Test func freshBlankPageSurvivesKnock() {
            let seeds = UInt64(3000)...3005
            var total = 0.0
            for seed in seeds {
                var p = Probe(name: "blank (4, 3) knock", seed: seed, nudge: Vec2(4, 3))
                p.desk = .paper
                p.fresh = true
                total += Self.run(p, writes: true).score.iou
            }
            let mean = total / Double(seeds.count)
            print(String(format: "[ink probe] fresh blank (4, 3) knock: mean writing IoU %.4f", mean))
            #expect(mean >= 0.7)
        }

        /// Ruled pages without earlier writing sliding along their rules' normal: the fresh word must not fake a jump
        /// (these runs jumped by about a third of a rule spacing, with over 200 false px).
        @Test(arguments: [UInt64(2307), 2308, 2313, 2318])
        func freshRuledPageSurvivesSlide(seed: UInt64) {
            var p = Probe(name: "ruled (0, 6) slide", seed: seed, slide: Vec2(0, 6))
            p.desk = .ruledPaper(spacing: 40)
            p.fresh = true
            let s = Self.run(p, writes: true).score
            print("[ink probe] fresh \(p.description): writing IoU \(s.iou), false \(s.falsePixels)")
            #expect(s.iou >= 0.65)
            #expect(s.falseShare < 0.05)
        }

        /// Hover-only knocks inside the search that anchor tiles used to hide from it (over 160 px of false ink).
        @Test(arguments: [UInt64(7012), 7018])
        func hoverKnockWithAnchors(seed: UInt64) {
            let h = Self.run(Probe(name: "(-15, -13) knock", seed: seed, nudge: Vec2(-15, -13)), writes: false).score
            print("[ink probe] hover (-15, -13) knock seed \(seed): \(h.capturedPixels) px")
            #expect(h.capturedPixels * 100 < h.truePixels)
        }

        /// A camera that repeats timestamps must not stop the registration's clock (doubts and candidates expire by
        /// it).
        @Test func survivesFrozenTimestamps() {
            Self.check(Probe(name: "(-11, -9) knock, frozen clock", seed: 7, nudge: Vec2(-11, -9), frozenClock: true))
        }

        /// Hover-only knocks inside the search (DESKNOTES_INK_SWEEP=1 only: about 3 minutes). A regression check, not
        /// held-out evidence: the seeds were picked before they were run, but variants of later changes were compared
        /// on them. Measured 60 of 60 within the hover bound (under 1 % of the word's area captured; `development` 0 of
        /// 60); gated at 90 %.
        @Test func hoverKnocks() {
            guard ProcessInfo.processInfo.environment["DESKNOTES_INK_SWEEP"] == "1" else { return }
            let knocks: [(nudge: Vec2, seeds: ClosedRange<UInt64>)] = [
                (Vec2(-15, -13), 200...219), (Vec2(-12, -10), 220...239), (Vec2(14, 12), 240...259),
            ]
            var cases = 0
            var passed = 0
            for knock in knocks {
                for seed in knock.seeds {
                    let name = "(\(Int(knock.nudge.x)), \(Int(knock.nudge.y))) hover knock"
                    let h = Self.run(Probe(name: name, seed: seed, nudge: knock.nudge), writes: false).score
                    let ok = h.capturedPixels * 100 < h.truePixels
                    print("[ink probe] \(name) seed \(seed): \(h.capturedPixels) px (old \(h.falseOnOldInk))")
                    cases += 1
                    if ok { passed += 1 }
                }
            }
            print("[ink probe] hover knocks: \(passed) of \(cases) cases pass")
            #expect(passed * 10 >= cases * 9)
        }

        /// A fresh seed range (DESKNOTES_INK_SWEEP=1 only: about 9 minutes): still, (3, 4)-sliding and (4, 3)-nudged
        /// pages, at least 95 % of which meet the probe bounds; and pages sliding (8, 6) or (−6, 8) px while the word
        /// is written (the drift lags such a slide), at least 75 % of which do (`development` before #77: 4 of 16 on
        /// seeds 33–40).
        @Test func freshSeeds() {
            guard ProcessInfo.processInfo.environment["DESKNOTES_INK_SWEEP"] == "1" else { return }
            var cases = 0
            var passed = 0
            var slides = 0
            var slidesPassed = 0
            for seed in UInt64(20)...40 {
                let probes = [
                    Probe(name: "still", seed: seed), Probe(name: "slide (3, 4)", seed: seed, slide: Vec2(3, 4)),
                    Probe(name: "(4, 3) nudge", seed: seed, nudge: Vec2(4, 3)),
                ]
                for probe in probes {
                    let (h, w) = Self.measure(probe)
                    cases += 1
                    if Self.passes(h, w) { passed += 1 }
                }
                for slide in [Vec2(8, 6), Vec2(-6, 8)] {
                    let (h, w) = Self.measure(Probe(name: "large slide", seed: seed, slide: slide))
                    slides += 1
                    if Self.passes(h, w) { slidesPassed += 1 }
                }
            }
            print("[ink probe] sweep: \(passed) of \(cases) cases pass; large slides: \(slidesPassed) of \(slides)")
            #expect(passed * 100 >= cases * 95)
            #expect(slidesPassed * 100 >= slides * 75)
        }
    }
#endif
