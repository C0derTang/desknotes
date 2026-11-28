import Foundation
import Testing

@testable import DeskNotesCore

private struct SeededRNG: RandomNumberGenerator {
    var state: UInt64
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}

private func randomQuad(_ rng: inout SeededRNG, jitter: Double = 0.2) -> [Vec2] {
    let base = [Vec2(0.15, 0.15), Vec2(0.85, 0.15), Vec2(0.85, 0.85), Vec2(0.15, 0.85)]
    return base.map {
        $0 + Vec2(Double.random(in: -jitter...jitter, using: &rng), Double.random(in: -jitter...jitter, using: &rng))
    }
}

@Suite struct HomographyTests {
    @Test func roundTrip() {
        var rng = SeededRNG(state: 42)
        for _ in 0..<50 {
            let src = randomQuad(&rng, jitter: 0.1)
            let dst = randomQuad(&rng, jitter: 0.1)
            let h = try! #require(Homography(from: src, to: dst))
            for i in 0..<4 { #expect(h.apply(src[i]).distance(to: dst[i]) < 1e-9) }
            let inv = try! #require(h.inverse)
            for _ in 0..<100 {
                let p = Vec2(Double.random(in: 0.3...0.7, using: &rng), Double.random(in: 0.3...0.7, using: &rng))
                #expect(inv.apply(h.apply(p)).distance(to: p) < 1e-9)
            }
        }
    }

    @Test func degenerateReturnsNil() {
        let sq = [Vec2(0, 0), Vec2(1, 0), Vec2(1, 1), Vec2(0, 1)]
        #expect(Homography(from: sq, to: [Vec2(0, 0), Vec2(1, 1), Vec2(2, 2), Vec2(3, 3)]) == nil)
        #expect(Homography(from: [Vec2(0, 0), Vec2(0, 0), Vec2(1, 1), Vec2(0, 1)], to: sq) == nil)
        #expect(Homography(from: Array(sq.prefix(3)), to: sq) == nil)
        #expect(Homography(from: sq, to: Array(sq.prefix(3))) == nil)
        #expect(Homography(from: [], to: []) == nil)
    }

    @Test func concatenation() {
        let sq = [Vec2(0, 0), Vec2(1, 0), Vec2(1, 1), Vec2(0, 1)]
        let a = Homography(from: sq, to: [Vec2(0.1, 0.1), Vec2(0.9, 0.2), Vec2(0.8, 0.9), Vec2(0.2, 0.8)])!
        let b = Homography(from: sq, to: [Vec2(0, 0), Vec2(2, 0), Vec2(2, 3), Vec2(0, 3)])!
        let p = Vec2(0.3, 0.6)
        #expect(a.concatenated(with: b).apply(p).distance(to: a.apply(b.apply(p))) < 1e-9)
        #expect(Homography.identity.apply(p) == p)
        #expect(a.concatenated(with: a.inverse!).apply(p).distance(to: p) < 1e-9)
    }

    @Test func quadMapping() throws {
        var rng = SeededRNG(state: 7)
        for _ in 0..<20 {
            let q = randomQuad(&rng, jitter: 0.1)
            let map = try #require(QuadDeskMapping(corners: q))
            let unit = [Vec2(0, 0), Vec2(1, 0), Vec2(1, 1), Vec2(0, 1)]
            for i in 0..<4 { #expect(map.deskPoint(fromImage: q[i]).distance(to: unit[i]) < 1e-9) }
            // Diagonal intersection of TL-BR and TR-BL.
            let d1 = q[2] - q[0], d2 = q[3] - q[1]
            let t = (q[1] - q[0]).cross(d2) / d1.cross(d2)
            let center = q[0] + d1 * t
            #expect(map.deskPoint(fromImage: center).distance(to: Vec2(0.5, 0.5)) < 1e-9)
            let p = Vec2(0.3, 0.7)
            #expect(map.deskPoint(fromImage: map.imagePoint(fromDesk: p)).distance(to: p) < 1e-9)
            #expect(map.imagePoint(fromDesk: Vec2(0.5, 0.5)).distance(to: center) < 1e-9)
        }
    }

    @Test func quadRejectsBadInputAndCodes() throws {
        #expect(QuadDeskMapping(corners: [Vec2(0, 0), Vec2(1, 1), Vec2(1, 0), Vec2(0, 1)]) == nil)
        #expect(QuadDeskMapping(corners: [Vec2(0, 0), Vec2(1, 0)]) == nil)
        let map = try #require(
            QuadDeskMapping(corners: [Vec2(0.1, 0.1), Vec2(0.9, 0.15), Vec2(0.85, 0.9), Vec2(0.2, 0.8)]))
        let back = try JSONDecoder().decode(QuadDeskMapping.self, from: JSONEncoder().encode(map))
        #expect(back == map)
    }

    @Test func aspect() throws {
        let map = try #require(
            QuadDeskMapping(corners: [Vec2(0.25, 0.25), Vec2(0.75, 0.25), Vec2(0.75, 0.75), Vec2(0.25, 0.75)]))
        // 0.5*960 by 0.5*720 pixels.
        let expectedAspect: Double = 960.0 / 720.0
        #expect(abs(map.estimatedAspect(imageSize: Vec2(960, 720)) - expectedAspect) < 1e-9)
    }

    @Test func orderingAndConvexity() throws {
        let tl = Vec2(0.2, 0.2), tr = Vec2(0.8, 0.25), br = Vec2(0.75, 0.8), bl = Vec2(0.15, 0.7)
        let expected = [tl, tr, br, bl]
        var rng = SeededRNG(state: 3)
        for _ in 0..<20 {
            #expect(QuadGeometry.orderCorners(expected.shuffled(using: &rng)) == expected)
        }
        // Rectangle rotated 20 degrees about its center.
        let (c, sn, cs) = (Vec2(0.5, 0.5), sin(20.0 * .pi / 180), cos(20.0 * .pi / 180))
        let rect = [Vec2(-0.3, -0.2), Vec2(0.3, -0.2), Vec2(0.3, 0.2), Vec2(-0.3, 0.2)].map {
            c + Vec2($0.x * cs - $0.y * sn, $0.x * sn + $0.y * cs)
        }
        #expect(QuadGeometry.orderCorners([rect[2], rect[0], rect[3], rect[1]]) == rect)
        #expect(QuadGeometry.orderCorners([tl, tr, br]) == nil)
        #expect(QuadGeometry.isConvex(expected))
        #expect(!QuadGeometry.isConvex([tl, br, tr, bl]))
        #expect(!QuadGeometry.isConvex([tl, tr, Vec2(0.5, 0.2), bl]))
        #expect(!QuadGeometry.isConvex([tl, tl, tl, tl]))
    }
}
