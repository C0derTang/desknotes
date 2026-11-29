import DeskNotesCore
import DeskNotesTestSupport
import Foundation
import Testing

@Suite struct PenTraceContextTests {
    /// A 960×720 image whose left `neutralShare` of columns is light gray paper and the rest orange-brown.
    static func image(neutralShare: Double) -> BGRAImage {
        let width = 960
        let height = 720
        var pixels = [UInt8](repeating: 255, count: width * height * 4)
        let split = Int(Double(width) * neutralShare)
        for y in 0..<height {
            for x in 0..<width {
                let i = (y * width + x) * 4
                let (r, g, b): (UInt8, UInt8, UInt8) = x < split ? (205, 200, 200) : (200, 120, 60)
                pixels[i] = b
                pixels[i + 1] = g
                pixels[i + 2] = r
            }
        }
        return BGRAImage(width: width, height: height, pixels: pixels)
    }

    static func frame(_ image: BGRAImage, t: TimeInterval) -> FrameInput {
        FrameInput(timestamp: t, image: image, hands: [])
    }

    /// `image` with a warm camera cast (green and blue scaled down).
    static func cast(_ image: BGRAImage, green: Double, blue: Double) -> BGRAImage {
        var out = image
        for i in stride(from: 0, to: out.pixels.count, by: 4) {
            out.pixels[i] = UInt8(Double(out.pixels[i]) * blue)
            out.pixels[i + 1] = UInt8(Double(out.pixels[i + 1]) * green)
        }
        return out
    }

    @Test func skinExitOnPaperEvenWithAWarmCast() {
        let scene = RealLikeScenes.make(seed: 2)
        for (green, blue) in [(1.0, 1.0), (0.95, 0.88), (0.95, 0.82), (0.9, 0.75)] {
            let context = PenTraceContext()
            let image = Self.cast(scene.frame.image, green: green, blue: blue)
            let applies = context.skinExitApplies(Self.frame(image, t: 0))
            #expect(applies, "cast g×\(green) b×\(blue)")
        }
    }

    @Test func noSkinExitOnWood() {
        let scene = SceneRenderer.render(SceneSpec(desk: .wood(seed: 3)))
        let context = PenTraceContext()
        let applies = context.skinExitApplies(Self.frame(scene.image, t: 0))
        #expect(!applies)
    }

    /// The decision is sticky (on ≥ 0.2, off < 0.1) and only re-evaluated every `recheckInterval` seconds.
    @Test func skinExitDecisionIsSticky() {
        let context = PenTraceContext()
        let paper = Self.image(neutralShare: 0.6)
        let between = Self.image(neutralShare: 0.15)
        let wood = Self.image(neutralShare: 0.0)
        let start = context.skinExitApplies(Self.frame(paper, t: 0))
        // A wood frame within the recheck interval does not change the decision …
        let soon = context.skinExitApplies(Self.frame(wood, t: 0.5))
        // … a borderline frame at the recheck keeps it on (hysteresis) …
        let borderline = context.skinExitApplies(Self.frame(between, t: 1.0))
        // … and a clearly non-neutral desk at the next recheck turns it off, until the desk is clearly neutral.
        let off = context.skinExitApplies(Self.frame(wood, t: 2.0))
        let stillOff = context.skinExitApplies(Self.frame(between, t: 3.0))
        let backOn = context.skinExitApplies(Self.frame(paper, t: 4.0))
        #expect(start)
        #expect(soon)
        #expect(borderline)
        #expect(!off)
        #expect(!stillOff)
        #expect(backOn)
    }
}
