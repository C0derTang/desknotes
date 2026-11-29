import DeskNotesCore
import DeskNotesTestSupport
import Foundation
import Testing

/// Golden hashes of rendered synthetic scenes: renderer speed-ups must keep the output bit-identical per seed (every
/// accuracy threshold in the image-analysis suites was tuned on these exact pixels). The hashes were taken from the
/// renderer before the #84 speed-ups. A deliberate appearance change updates them in the same PR, with the reason.
@Suite struct SceneRendererGoldenTests {
    static let size = Vec2(960, 720)

    /// FNV-1a 64 over the BGRA bytes.
    static func hash(_ image: BGRAImage) -> UInt64 {
        var h: UInt64 = 0xCBF2_9CE4_8422_2325
        image.pixels.withUnsafeBufferPointer { buffer in
            for byte in buffer {
                h ^= UInt64(byte)
                h = h &* 0x0000_0100_0000_01B3
            }
        }
        return h
    }

    /// Every desk texture, pen (lifted, touching, motion-blurred, color marker), each hand pose, extra skin,
    /// the index finger over the pen, sliding paper, blur and noise settings.
    static func specs() -> [(name: String, spec: SceneSpec)] {
        let pen = PenSpec(tip: Vec2(0.42, 0.45), height: 4)
        let grip = SyntheticHand.penGripPlacement(for: pen, scale: 340, imageSize: size)
        let ink: [Vec2] = [Vec2(0.2, 0.4), Vec2(0.3, 0.42), Vec2(0.38, 0.44)]
        var out: [(name: String, spec: SceneSpec)] = []
        out.append(("woodWriting", SceneSpec(desk: .wood(seed: 7), pen: pen, hands: [grip], inkPolyline: ink, seed: 3)))
        out.append(("emptyWood", SceneSpec(desk: .wood(seed: 2), seed: 11)))
        var touching = PenSpec(tip: Vec2(0.55, 0.5), tipMarkerColor: (r: 220, g: 40, b: 40))
        touching.nibLength = 30
        let touchingGrip = SyntheticHand.penGripPlacement(for: touching, scale: 300, imageSize: size)
        out.append(
            (
                "paperMarkerMotion",
                SceneSpec(
                    desk: .paper, pen: touching, hands: [touchingGrip], inkStrokes: [ink, [Vec2(0.5, 0.6)]], seed: 5,
                    blurSigma: 1.4, penMotion: Vec2(4, -1.5)
                )
            ))
        out.append(
            (
                "ruledSliding",
                SceneSpec(
                    desk: .ruledPaper(spacing: 22), pen: pen, hands: [grip], inkPolyline: ink, seed: 6,
                    deskOffset: Vec2(1.75, -2.5)
                )
            ))
        let lifted = PenSpec(tip: Vec2(0.4, 0.5), height: 6, bodyColor: (r: 110, g: 98, b: 96))
        let liftedGrip = SyntheticHand.penGripPlacement(for: lifted, scale: 320, imageSize: size)
        out.append(
            (
                "linedUnderIndex",
                SceneSpec(
                    desk: .linedPaper(seed: 9), light: LightSpec(direction: Vec2(0.6, -0.8), shadowPixelsPerMM: 4),
                    pen: lifted, hands: [liftedGrip], seed: 8, penUnderIndexFinger: true, deskOffset: Vec2(0.5, 1),
                    skinColor: (r: 112, g: 74, b: 54),
                    extraSkin: [(a: Vec2(380, 420), b: Vec2(430, 470), radius: 14)]
                )
            ))
        out.append(
            (
                "linedMarginNoNoise",
                SceneSpec(desk: .linedPaper(seed: 4, marginX: 160), noiseSigma: 0, seed: 1, blurSigma: 0)
            ))
        let poses: [SyntheticHandPose] = [.point, .twoFinger(spread: 0.2), .openPalm, .fist]
        var hands: [SyntheticHandPlacement] = []
        for (k, pose) in poses.enumerated() {
            let anchor = Vec2(0.2 + 0.2 * Double(k), 0.85)
            hands.append((pose: pose, anchor: anchor, rotation: 0.2 * Double(k) - 0.3, scale: 260))
        }
        out.append(("poses", SceneSpec(desk: .plain(gray: 120), hands: hands, seed: 12, blurSigma: 3)))
        // Pen and hand over the left and top borders (blur edge clamping next to drawn pixels).
        let corner = PenSpec(tip: Vec2(0.004, 0.006), height: 2, axisAngle: 0.6, length: 120, bodyWidth: 10)
        let cornerGrip = SyntheticHand.penGripPlacement(for: corner, scale: 330, imageSize: size)
        out.append(("edges", SceneSpec(desk: .wood(seed: 5), pen: corner, hands: [cornerGrip], seed: 13)))
        out.append(("smallPlain", SceneSpec(size: (320, 240), desk: .plain(gray: 90), hands: [hands[0]], seed: 2)))
        return out
    }

    static let golden: [String: UInt64] = [
        "woodWriting": 0x2a22_f782_84a1_dba2, "emptyWood": 0x3010_2b80_814a_7293,
        "paperMarkerMotion": 0x54c0_d42a_6af8_6e54, "ruledSliding": 0xffae_942d_53e6_81c4,
        "linedUnderIndex": 0x2d75_8688_f899_4c98, "linedMarginNoNoise": 0x8166_a8a9_8988_86f1,
        "poses": 0xe3ea_3980_e28b_b348, "smallPlain": 0x4c4e_ffe8_3187_e874, "edges": 0x9e28_b83d_bfdd_d859,
        "writing0": 0x517f_81af_7272_49a4, "writing22": 0x12e7_26da_72f1_31b7, "writing33": 0x4727_7c10_bda5_a018,
        "writing66": 0x4b8f_f70e_d482_183e, "realLike": 0x5556_ecb9_de17_2db9, "onset": 0x31b5_6f1d_0e56_410b,
        "ruledSlide0": 0x0638_6658_0981_45af, "ruledSlide1": 0x75a0_ad98_b625_ff6d,
        "ruledSlide2": 0x1177_273e_518f_f967,
        "ruledSlide3": 0x86f9_36cd_a82d_efca, "linedSlide0": 0x8d7a_95a6_85f8_926f,
        "linedSlide1": 0x40c6_3bd1_7e9f_b34e,
        "linedSlide2": 0xbe3b_0fb4_d11f_aef4, "linedSlide3": 0xd4bb_5a15_63e0_cf52,
    ]

    @Test func renderedScenesMatchGoldenHashes() {
        // Three passes: the desk is stored on its second request, its blurred version on the third, so the passes
        // cover painting, a cached desk with a full blur, and a cached desk with the partial blur.
        for pass in 0..<3 {
            for (name, spec) in Self.specs() {
                let rendered = SceneRenderer.render(spec)
                let h = Self.hash(rendered.image)
                if pass == 0 { print("[golden] \(name) 0x\(String(h, radix: 16))") }
                #expect(Self.golden[name] == h, "\(name) pass \(pass)")
                #expect(rendered.luma == rendered.image.luma(), "\(name) luma")
            }
        }
    }

    /// Scripted sequences (writing with lifts and motion blur, real-like frames, ink-onset framing) stay bit-identical.
    @Test func scriptedScenesMatchGoldenHashes() {
        let writing = Scenarios.writingStrokes(
            strokes: [[Vec2(0.3, 0.4), Vec2(0.4, 0.42)], [Vec2(0.45, 0.4), Vec2(0.47, 0.5)]], fps: 30, liftHeightMM: 6,
            seed: 3)
        var frames: [(name: String, image: BGRAImage)] = []
        for i in [0, writing.count / 3, writing.count / 2, writing.count - 1] {
            frames.append(("writing\(i)", SceneRenderer.render(writing[i].spec).image))
        }
        let real = RealLikeScenes.make(seed: 4, frame: 3, variant: RealLikeScenes.variant(.alongMiddleFinger, index: 2))
        frames.append(("realLike", real.frame.image))
        // Pages sliding under the hand: the rules move every frame, the page under them does not.
        let offsets = [Vec2(0.3, 0.1), Vec2(1.2, -0.7), Vec2(2.5, 2), Vec2(-1.75, 0.5)]
        for (k, offset) in offsets.enumerated() {
            var spec = writing[writing.count / 2 + k].spec
            spec.deskOffset = offset
            spec.desk = .ruledPaper(spacing: 24)
            spec.blurSigma = 1.6
            frames.append(("ruledSlide\(k)", SceneRenderer.render(spec).image))
            spec.desk = .linedPaper(seed: 3, marginX: 170)
            spec.blurSigma = 1
            frames.append(("linedSlide\(k)", SceneRenderer.render(spec).image))
        }
        let onset = InkOnsetScenario.occludedFrames(seed: 1)
        frames.append(("onset", SceneRenderer.render(onset[onset.count / 2].spec).image))
        for (name, image) in frames {
            let h = Self.hash(image)
            print("[golden] \(name) 0x\(String(h, radix: 16))")
            #expect(Self.golden[name] == h, "\(name)")
        }
    }
}
