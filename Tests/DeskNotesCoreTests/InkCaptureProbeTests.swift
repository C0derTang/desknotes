import DeskNotesTestSupport
import Foundation
import Testing

@testable import DeskNotesCore

#if !DEBUG
    /// Release only (rendering and capture are slow unoptimized): page motion the drift tracker must survive, on seeds
    /// and pen readings other than the main tests'. Probes that fail today are known issues until #77 lands.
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
            /// Why the probe fails today (recorded as a known issue until #77's robust alignment lands).
            var knownIssue: String?

            var description: String { "\(name) seed \(seed)" }

            func scene(writes: Bool) -> InkCaptureScenario.Scene {
                InkCaptureScenario.scene(
                    seed: seed, slide: slide, nudge: nudge, nudgeFrames: nudgeFrames, nudgeAt: nudgeAt,
                    returnAfter: returnAfter, wobble: wobble, writes: writes)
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

        static func check(_ probe: Probe) {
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
            #expect(h.capturedPixels * 100 < h.truePixels)
            #expect(w.iou >= 0.7)
            #expect(w.falseShare < 0.05)
            #expect(w.falseOnOldInk <= w.truePixels / 50)
        }

        static let probes: [Probe] = [
            Probe(name: "(4, 3) nudge at 50%", seed: 6, nudge: Vec2(4, 3)),
            Probe(name: "(4, 3) nudge at 50%", seed: 9, nudge: Vec2(4, 3)),
            Probe(name: "(5, 4) nudge at 30%", seed: 6, nudge: Vec2(5, 4), nudgeAt: 0.3),
            Probe(
                name: "(5, 4) nudge at 70%", seed: 6, nudge: Vec2(5, 4), nudgeAt: 0.7,
                knownIssue:
                    "#77: the knock is followed only after misaligned frames are judged (old-ink ghosts); #78's pending-tile"
                    + " re-reads leave hover at 4 px (3 on development)"),
            Probe(name: "(6, 5) knock and return", seed: 9, nudge: Vec2(6, 5), nudgeAt: 0.4, returnAfter: 40),
            Probe(
                name: "±1 px wobble every 4 frames", seed: 8, wobble: Vec2(1, 1),
                knownIssue:
                    "#77: the drift cannot follow a rocking page and misaligned frames are judged; with #78's pending-tile"
                    + " re-reads writing is IoU 0.57 / 143 false px (0.62 / 120 on development)"),
            Probe(
                name: "(-11, -9) knock", seed: 7, nudge: Vec2(-11, -9),
                knownIssue: "#77: knocks past the ±12 px coarse search are never found"),
            Probe(
                name: "(-14, -12) knock", seed: 7, nudge: Vec2(-14, -12),
                knownIssue: "#77: knocks past the ±12 px coarse search are never found"),
        ]

        @Test(arguments: probes)
        func survivesPageMotion(_ probe: Probe) {
            if let reason = probe.knownIssue {
                withKnownIssue(Comment(rawValue: reason)) { Self.check(probe) }
            } else {
                Self.check(probe)
            }
        }

        /// A fresh seed range (DESKNOTES_INK_SWEEP=1 only: about 5 minutes): still, sliding and (4, 3)-nudged pages.
        /// Failures are recorded as intermittent known issues (#77): the sweep measures, it does not gate.
        @Test func freshSeeds() {
            guard ProcessInfo.processInfo.environment["DESKNOTES_INK_SWEEP"] == "1" else { return }
            for seed in UInt64(20)...40 {
                withKnownIssue("#77: alignment is fragile on some seeds", isIntermittent: true) {
                    Self.check(Probe(name: "still", seed: seed))
                    Self.check(Probe(name: "slide (3, 4)", seed: seed, slide: Vec2(3, 4)))
                    Self.check(Probe(name: "(4, 3) nudge", seed: seed, nudge: Vec2(4, 3)))
                }
            }
        }
    }
#endif
