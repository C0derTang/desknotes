import Foundation
import Testing

@testable import DeskNotesCore

/// Tiny deterministic splitmix64 generator for seeded noise.
private struct SplitMix64 {
    var state: UInt64
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
    mutating func uniform() -> Double { Double(next() >> 11) / Double(1 << 53) }
    /// Standard normal via Box–Muller.
    mutating func gaussian() -> Double {
        let u1 = max(uniform(), 1e-12)
        let u2 = uniform()
        return (-2 * log(u1)).squareRoot() * cos(2 * Double.pi * u2)
    }
}

private func stdDev(_ xs: [Double]) -> Double {
    let m = xs.reduce(0, +) / Double(xs.count)
    return (xs.map { ($0 - m) * ($0 - m) }.reduce(0, +) / Double(xs.count)).squareRoot()
}

@Suite struct OneEuroFilterTests {
    /// Params used for the lag/noise acceptance tests (30 fps).
    static let minCutoff = 0.3
    static let beta = 0.06
    static let derivativeCutoff = 0.5

    @Test func firstSamplePassesThroughAndConstantConverges() {
        var f = OneEuroFilter()
        #expect(f.filter(42, at: 0) == 42)
        var y = 0.0
        for i in 1...200 { y = f.filter(7, at: Double(i) / 30) }
        #expect(abs(y - 7) < 1e-9)
    }

    @Test func stationaryNoiseReduced() {
        var rng = SplitMix64(state: 12345)
        var f = OneEuroFilter(minCutoff: Self.minCutoff, beta: Self.beta, derivativeCutoff: Self.derivativeCutoff)
        var input: [Double] = []
        var output: [Double] = []
        for i in 0..<600 {
            let x = 100 + 2 * rng.gaussian()
            let y = f.filter(x, at: Double(i) / 30)
            if i >= 60 {
                input.append(x)
                output.append(y)
            }
        }
        let ratio = stdDev(output) / stdDev(input)
        print("OneEuro noise ratio: \(ratio)")
        #expect(ratio < 0.35)
    }

    @Test func rampLagSmall() {
        var f = OneEuroFilter(minCutoff: Self.minCutoff, beta: Self.beta, derivativeCutoff: Self.derivativeCutoff)
        var lag = 0.0
        for i in 0...15 {
            let t = Double(i) / 30
            let x = 300 * t
            lag = x - f.filter(x, at: t)
        }
        print("OneEuro ramp lag at 0.5s: \(lag)")
        #expect(abs(lag) < 4)
    }

    @Test func irregularAndNonPositiveDtAreFinite() {
        var f = OneEuroFilter()
        _ = f.filter(1, at: 1.0)
        #expect(f.filter(5, at: 1.0).isFinite)
        #expect(f.filter(5, at: 0.5).isFinite)
        #expect(f.filter(6, at: 1.013).isFinite)
        #expect(f.filter(8, at: 1.2).isFinite)
        var g = OneEuroFilter2D()
        _ = g.filter(Vec2(1, 1), at: 0)
        let p = g.filter(Vec2(2, 2), at: 0)
        #expect(p.x.isFinite && p.y.isFinite)
        let q = g.filter(Vec2(2, 2), at: -1)
        #expect(q.x.isFinite && q.y.isFinite)
    }

    @Test func resetRestartsPassThrough() {
        var f = OneEuroFilter()
        _ = f.filter(0, at: 0)
        _ = f.filter(10, at: 0.03)
        f.reset()
        #expect(f.filter(99, at: 5) == 99)
    }

    @Test func filter2D() {
        var f = OneEuroFilter2D(minCutoff: Self.minCutoff, beta: Self.beta, derivativeCutoff: Self.derivativeCutoff)
        #expect(f.filter(Vec2(3, 4), at: 0) == Vec2(3, 4))
        var rng = SplitMix64(state: 99)
        var ins: [Double] = []
        var outs: [Double] = []
        for i in 1..<600 {
            let x = 50 + 2 * rng.gaussian()
            let y = f.filter(Vec2(x, 20), at: Double(i) / 30)
            if i > 60 {
                ins.append(x)
                outs.append(y.x)
            }
        }
        #expect(stdDev(outs) < 0.35 * stdDev(ins))
        f.reset()
        #expect(f.filter(Vec2(9, 9), at: 100) == Vec2(9, 9))
        var lag = 0.0
        f.reset()
        for i in 0...15 {
            let t = Double(i) / 30
            let p = Vec2(300 * t, 150 * t)
            lag = (p - f.filter(p, at: t)).length
        }
        let maxLag: Double = 4 * 1.2
        #expect(lag < maxLag)
    }
}

@Suite struct StrokeSmoothingTests {
    @Test func rdpCollinearCollapses() {
        let pts = (0..<50).map { Vec2(Double($0), 2 * Double($0)) }
        #expect(StrokeSmoothing.simplify(pts, tolerance: 0.01) == [pts[0], pts[49]])
    }

    @Test func rdpKeepsCornerAndZeroToleranceKeepsAll() {
        let pts = [Vec2(0, 0), Vec2(5, 0), Vec2(10, 0), Vec2(10, 5), Vec2(10, 10)]
        #expect(StrokeSmoothing.simplify(pts, tolerance: 0.1) == [Vec2(0, 0), Vec2(10, 0), Vec2(10, 10)])
        let wiggle = (0..<20).map { Vec2(Double($0), Double($0 % 2) * 0.5) }
        #expect(StrokeSmoothing.simplify(wiggle, tolerance: 0).count == wiggle.count)
    }

    @Test func rdpLargeInput() {
        let pts = (0..<10_000).map { Vec2(Double($0), sin(Double($0) * 0.01) * 100) }
        let out = StrokeSmoothing.simplify(pts, tolerance: 0.5)
        #expect(out.count < pts.count && out.first == pts.first && out.last == pts.last)
    }

    @Test func catmullRomPassesThroughPoints() {
        let pts = [Vec2(0, 0), Vec2(10, 5), Vec2(20, -5), Vec2(30, 0), Vec2(35, 20)]
        let n = 8
        let out = StrokeSmoothing.catmullRom(pts, samplesPerSegment: n)
        #expect(out.count == (pts.count - 1) * n + 1)
        for (i, p) in pts.enumerated() {
            #expect(out[i * n].distance(to: p) < 1e-9)
        }
    }

    @Test func catmullRomDegenerate() {
        #expect(StrokeSmoothing.catmullRom([], samplesPerSegment: 4).isEmpty)
        #expect(StrokeSmoothing.catmullRom([Vec2(1, 1)], samplesPerSegment: 4) == [Vec2(1, 1)])
        let two = [Vec2(0, 0), Vec2(1, 1)]
        #expect(StrokeSmoothing.catmullRom(two, samplesPerSegment: 4) == two)
        let dup = [Vec2(0, 0), Vec2(0, 0), Vec2(5, 5), Vec2(5, 5), Vec2(9, 1), Vec2(9, 1)]
        let out = StrokeSmoothing.catmullRom(dup, samplesPerSegment: 5)
        #expect(out.allSatisfy { $0.x.isFinite && $0.y.isFinite })
        #expect(out.first == Vec2(0, 0) && out.last == Vec2(9, 1))
    }

    @Test func resampleSpacing() {
        let raw = [Vec2(0, 0), Vec2(30, 0), Vec2(30, 40), Vec2(70, 40), Vec2(100, 90)]
        let out = StrokeSmoothing.resample(raw, spacing: 3)
        #expect(out.count > 10)
        for i in 1..<(out.count - 1) {
            let d = out[i].distance(to: out[i - 1])
            #expect(abs(d - 3) / 3 < 0.01)
        }
        #expect(out.last == raw.last)
    }

    @Test func dedupeKeepsEnds() {
        let pts = [Vec2(0, 0), Vec2(0.1, 0), Vec2(0.2, 0), Vec2(5, 0), Vec2(5.05, 0)]
        let out = StrokeSmoothing.dedupe(pts, minDistance: 1)
        #expect(out == [Vec2(0, 0), Vec2(5, 0), Vec2(5.05, 0)])
    }
}
