import Testing

@testable import DeskNotesCore

@Suite struct ContractsTests {
    @Test func vecMath() {
        let a = Vec2(3, 4)
        #expect(a.length == 5)
        #expect(abs(a.normalized.length - 1) < 1e-12)
        #expect(Vec2.zero.normalized == .zero)
        #expect(Vec2(1, 0).cross(Vec2(0, 1)) == 1)
    }

    @Test func lumaBilinear() {
        let img = LumaImage(width: 2, height: 1, pixels: [0, 200])
        #expect(img.sample(atPixel: Vec2(0.5, 0.5)) == 0)
        #expect(img.sample(atPixel: Vec2(1.5, 0.5)) == 200)
        #expect(img.sample(atPixel: Vec2(1.0, 0.5)) == 100)
    }

    @Test func bgraToLuma() {
        let img = BGRAImage(width: 1, height: 1, pixels: [255, 255, 255, 255])
        #expect(img.luma().pixels[0] >= 254)
    }

    @Test func handPointConfidenceGate() {
        let h = HandObservation(joints: [.wrist: JointPoint(location: Vec2(0.5, 0.5), confidence: 0.1)])
        #expect(h.point(.wrist) == nil)
        #expect(h.point(.wrist, minConfidence: 0.05) == Vec2(0.5, 0.5))
    }
}
