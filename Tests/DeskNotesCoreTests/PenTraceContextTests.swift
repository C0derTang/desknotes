import DeskNotesTestSupport
import Foundation
import Testing

@testable import DeskNotesCore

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

    /// Accepted tips are matched to hands by anchor, not by their index in `FrameInput.hands`: two hands swapping
    /// order must not share a prior.
    @Test func acceptedTipFollowsTheHandNotItsIndex() {
        let context = PenTraceContext()
        let palm = 200.0
        let left = Vec2(200, 400)
        let right = Vec2(700, 420)
        let tip = Vec2(0.25, 0.3)
        context.recordAccepted(tip, anchor: left, palm: palm, at: 1.0)
        let maxAge = 0.075
        let t: TimeInterval = 1.0 + 1.0 / 30
        // The same hand, moved a little: its tip.
        let near = left + Vec2(12, -8)
        let same = context.acceptedTip(before: t, anchor: near, palm: palm, maxAge: maxAge)
        // The other hand (now first in the frame) gets nothing.
        let other = context.acceptedTip(before: t, anchor: right, palm: palm, maxAge: maxAge)
        // Too old, or from the same frame: nothing.
        let late = context.acceptedTip(before: 1.2, anchor: near, palm: palm, maxAge: maxAge)
        let sameFrame = context.acceptedTip(before: 1.0, anchor: near, palm: palm, maxAge: maxAge)
        #expect(same == tip)
        #expect(other == nil)
        #expect(late == nil)
        #expect(sameFrame == nil)
        // A second hand's tip is kept separately.
        let rightTip = Vec2(0.7, 0.35)
        context.recordAccepted(rightTip, anchor: right, palm: palm, at: 1.0)
        let forRight = context.acceptedTip(before: t, anchor: right, palm: palm, maxAge: maxAge)
        let forLeft = context.acceptedTip(before: t, anchor: near, palm: palm, maxAge: maxAge)
        #expect(forRight == rightTip)
        #expect(forLeft == tip)
    }

    /// The direction prior is up in the frame by default and follows the desk calibration: desk-space up mapped
    /// into the image.
    @Test func directionPriorFollowsTheCalibration() throws {
        let size = Vec2(960, 720)
        let context = PenTraceContext()
        let initial = try #require(context.directionPrior(imageSize: size))
        let upError = initial.distance(to: Vec2(0, -1))
        #expect(upError < 1e-9)
        context.setDirectionPrior(from: IdentityDeskMapping())
        let identity = try #require(context.directionPrior(imageSize: size))
        let identityError = identity.distance(to: Vec2(0, -1))
        #expect(identityError < 1e-9)
        // A calibration whose desk space is turned a quarter turn clockwise from the image: desk up is image left.
        let turned = Calibration(rotationQuarterTurns: 1).makeMapping()
        context.setDirectionPrior(from: turned)
        let left = try #require(context.directionPrior(imageSize: size))
        let leftError = left.distance(to: Vec2(-1, 0))
        #expect(leftError < 1e-6)
        // A keystoned quad: the prior follows the paper's up direction at its center (pixel space, unit length).
        let corners = [Vec2(0.3, 0.1), Vec2(0.7, 0.1), Vec2(0.9, 0.9), Vec2(0.1, 0.9)]
        context.setDirectionPrior(from: Calibration(corners: corners).makeMapping())
        let quad = try #require(context.directionPrior(imageSize: size))
        let length = quad.length
        #expect(abs(length - 1) < 1e-9)
        #expect(quad.y < -0.99)
        // No prior at all (any orientation).
        context.imageDirectionPrior = nil
        let none = context.directionPrior(imageSize: size)
        #expect(none == nil)
    }
}
