import Foundation

extension InkCapture {
    /// This frame's alignment points: page structure samples (frozen log luma and its gradient per raster pixel) and
    /// where they fall in the frame at the drift they were gathered at, in small blocks.
    struct AlignPoints {
        /// Image pixel position at the gather drift, and image pixels per raster pixel along x and y (the tile's).
        var image: [Vec2] = []
        var jx: [Vec2] = []
        var jy: [Vec2] = []
        /// Log structure luma and its gradient (per raster pixel).
        var e: [Float] = []
        var gx: [Float] = []
        var gy: [Float] = []
        /// Position on the page relative to its center (units of `linearScale` raster pixels), for the page's linear
        /// deformation.
        var u: [Float] = []
        var v: [Float] = []
        /// Index of each block's first point (plus the total count at the end).
        var blockStart: [Int] = []
        /// The blocks the page-wide estimate uses (every k-th, within `maxAlignPoints` points), and their point count.
        var globalBlocks: [Int] = []
        var globalCount = 0
        /// Scratch: residuals of one evaluation (NaN = off-frame).
        var residual: [Float] = []

        var count: Int { e.count }
        var blockCount: Int { max(blockStart.count - 1, 0) }

        /// Drops the points from index `n` on.
        mutating func truncate(to n: Int) {
            image.removeLast(image.count - n)
            jx.removeLast(jx.count - n)
            jy.removeLast(jy.count - n)
            e.removeLast(e.count - n)
            gx.removeLast(gx.count - n)
            gy.removeLast(gy.count - n)
            u.removeLast(u.count - n)
            v.removeLast(v.count - n)
        }

        mutating func removeAll() {
            image.removeAll(keepingCapacity: true)
            jx.removeAll(keepingCapacity: true)
            jy.removeAll(keepingCapacity: true)
            e.removeAll(keepingCapacity: true)
            gx.removeAll(keepingCapacity: true)
            gy.removeAll(keepingCapacity: true)
            u.removeAll(keepingCapacity: true)
            v.removeAll(keepingCapacity: true)
            blockStart.removeAll(keepingCapacity: true)
            globalBlocks.removeAll(keepingCapacity: true)
            globalCount = 0
        }
    }

    /// A Lucas–Kanade solution: the shift and the normal matrix it solved (Σ g gᵀ) over `points` points.
    struct FineShift {
        var shift = Vec2.zero
        var sxx = 0.0
        var sxy = 0.0
        var syy = 0.0
        var points = 0
    }

    /// A jump candidate: the frame that found it, the absolute drift it proposes and its gain over what the fine step
    /// explains (1 − cost ratio).
    struct JumpCandidate {
        var frame: Int32
        var target: Vec2
        var gain: Float
    }

    /// Log luma per 8-bit level (floored at 4).
    static let logTable: [Float] = (0...255).map { log(Float(max($0, 4))) }

    /// Alignment block edge (raster pixels) and the fewest points a block needs.
    static let alignBlock = 8
    static let minBlockPoints = 3

    /// A sudden mismatch: the frame's cost per point, after the fine step, at least this many times the recent level of
    /// the best alignment's (`stillLevel`, an average updated at `stillLevelRate` per frame, `unexplainedSlowdown`
    /// times slower while a sudden mismatch off any basin is not explained).
    static let jumpSurge: Float = 2
    static let stillLevelRate: Float = 0.1
    static let unexplainedSlowdown: Float = 10

    /// Basins: shifting the alignment by `basinStep` raster pixels along x or y must cost at least `basinRatio` times
    /// more, or the frame is on the plateau where nothing fits (misaligned by more than the structure is wide).
    static let basinStep = 2.0
    static let basinRatio: Float = 1.3

    /// Jump candidates per frame (refined from the cheapest grid shifts at least `seedSpacing` raster pixels apart),
    /// kept when at most `candidateSpread` times the frame's best candidate's cost.
    static let jumpSeeds = 6
    static let seedSpacing = 6.0
    static let candidateSpread: Float = 3

    /// A jump is applied once `jumpVotes` frames within the last `jumpWindow` found targets within `jumpAgreement`
    /// raster pixels of each other, with a total gain at least `dominance` times that of the best cluster elsewhere.
    static let jumpVotes = 3
    static let jumpWindow = 8
    static let jumpAgreement = 1.5
    static let dominance: Float = 1.5

    /// A frame whose own fine step is longer than `ownStep` raster pixels is judged on it (not on the smoothed drift)
    /// when the points left and right of their median agree on it within `splitTolerance`, and not judged otherwise.
    static let ownStep = 0.75
    static let splitTolerance = 0.3

    /// The page's linear deformation: coordinates in units of `linearScale` raster pixels from the page center; each
    /// Gauss–Newton step damped per point by `linearDamping` for the terms along the lines (x), `verticalDamping` for
    /// those across them (y: the points mostly lie along one or two lines of writing, so they say little about it)
    /// and `translationDamping` for the translation, at most `maxLinearStep` per coefficient; `linearGain` of the result
    /// is applied, and the coefficients stay within ±`maxLinear`.
    static let linearScale = 100.0
    static let linearDamping = 0.005
    static let verticalDamping = 0.05
    static let translationDamping = 0.0001
    static let maxLinearStep = 0.5
    static let linearGain = 0.15
    static let maxLinear = 4.0

    /// Largest |log residual| one alignment point contributes.
    static let alignResidualClamp: Float = 0.2

    /// Registers this frame with the page, before its tiles are judged; returns whether the page jumped (the next few
    /// frames settle) and whether the frame may be judged at all. The page model is a translation (`pageDrift`) plus a
    /// small linear deformation (`pageLinear`: the page bends and turns a little under the hand), both smoothed.
    ///
    /// Points: every other pixel of the `tiles` whose frozen structure (rules, margin, holes, old and captured ink) has
    /// a gradient, away from hands and the pen (`nearOccluders`) and from the fresh ink around the pen (`pen`, page
    /// raster, within `freshRadius`). The cost of a shift is the robust (clamped) sum of squared log-luma residuals
    /// frame − structure, each small block's mean residual removed (shadows and exposure scale luma, so they cancel in
    /// log).
    /// 1. Fine: `alignIterations` Lucas–Kanade steps δ = −A⁻¹ b (A = Σ g gᵀ, b = Σ g r), restricted to the directions
    ///    the points constrain (eigenvalue ≥ `minAlignEigen` per point: rules only fix the vertical), each at most a
    ///    pixel. What it explains (a slide, the page rocking by a pixel) is not a jump.
    /// 2. Coarse, on a sudden mismatch only: a grid of step 4 over ±`alignSearch`, refined by steps of 2 and 1 around
    ///    several of its cheapest shifts. A candidate is at least 2 pixels, at least `alignHysteresis` (and
    ///    `minJumpGain` per point) cheaper than what the fine step explains, and in a basin of its own. Every frame
    ///    votes for each of its candidates (handwriting, rules and a partial view can make a wrong shift the cheapest
    ///    on one frame); a jump is applied once enough frames agree (see `jumpVotes`). Frames with candidates not yet
    ///    confirmed are not judged.
    /// 3. The smoothed drift takes `fineGain` of a Gauss–Newton step of translation and linear deformation. A frame
    ///    whose own fine step is long is judged on it when two halves of its points agree on it (the page rocking),
    ///    and not judged otherwise; nor is a sudden mismatch off any basin (a knock not found yet).
    mutating func align(
        tiles: [Int], frame: FrameInput, mapping: any DeskMapping, nearOccluders: Occluders, pen: Vec2?,
        freshRadius: Double
    ) -> (settle: Bool, judge: Bool) {
        let c = configuration
        frameShift = .zero
        frameSure = true
        guard c.alignSearch > 0 else { return (false, true) }
        gatherAlignPoints(
            tiles: tiles, frame: frame, mapping: mapping, nearOccluders: nearOccluders, pen: pen,
            freshRadius: freshRadius)
        let count = alignPoints.globalCount
        guard count >= max(c.minAlignPoints, 1) else { return (false, true) }
        let blocks = alignPoints.globalBlocks
        let luma = frame.luma
        let still = alignmentCost(.zero, blocks: blocks, luma: luma)
        let fine = fineShift(blocks: blocks, luma: luma).shift
        let fineCost = fine == .zero ? still : alignmentCost(fine, blocks: blocks, luma: luma)
        let explained = min(still, fineCost)
        let level = explained / Float(count)
        let sudden = level >= Self.jumpSurge * stillLevel
        // Whether the fine step lands in a basin matters only on a sudden mismatch.
        let inBasin = !sudden || isBasin(at: fine, cost: fineCost, blocks: blocks, luma: luma)
        var bestCost = explained
        var candidates: [(d: Vec2, cost: Float)] = []
        if sudden {
            let found = jumpCandidates(blocks: blocks, luma: luma, still: still, explained: explained, count: count)
            candidates = found.candidates
            bestCost = min(bestCost, found.best)
        }
        // The recent level follows the best alignment's cost, slowly while a sudden mismatch off any basin is
        // unexplained (a knock not yet found must not become the norm).
        let slow = sudden && candidates.isEmpty && !inBasin
        let rate = slow ? Self.stillLevelRate / Self.unexplainedSlowdown : Self.stillLevelRate
        stillLevel += (bestCost / Float(count) - stillLevel) * rate
        if !candidates.isEmpty {
            return (vote(candidates, blocks: blocks, luma: luma, explained: explained), false)
        }
        // How sure the frame's own fine step is: the points left and right of their median must agree on it.
        if fine.length > Self.ownStep {
            frameShift = fine
            frameSure = splitDisagreement(blocks: blocks, luma: luma) <= Self.splitTolerance
        }
        // Fine tracking alone is noisy (a few tenths of a pixel per frame on a still page, more on real frames, whose
        // page also bends): smooth it.
        let solution = affineStep(blocks: blocks, luma: luma)
        let delta = solution.shift * c.fineGain
        pageDrift += delta
        let m = Self.maxLinear
        let linear = pageLinear + solution.linear * Self.linearGain
        pageLinear = SIMD4<Double>(
            min(max(linear[0], -m), m), min(max(linear[1], -m), m), min(max(linear[2], -m), m),
            min(max(linear[3], -m), m))
        return (delta.length > c.settleStep, !(sudden && !inBasin))
    }

    /// Where tile `t` lies in this frame (page → desk raster pixels) and whether it may be judged (see `align`).
    func tileRegistration(_ t: Int) -> (drift: Vec2, judge: Bool) {
        let base = baseDrift(t)
        guard frameShift != .zero else { return (base, true) }
        return (base + frameShift, frameSure)
    }

    /// Whether drift change `d` (costing `cost`) sits in a basin (see `basinRatio`).
    private mutating func isBasin(at d: Vec2, cost: Float, blocks: [Int], luma: LumaImage) -> Bool {
        let s = Self.basinStep
        let x =
            (alignmentCost(d + Vec2(s, 0), blocks: blocks, luma: luma)
                + alignmentCost(d - Vec2(s, 0), blocks: blocks, luma: luma)) / 2
        let y =
            (alignmentCost(d + Vec2(0, s), blocks: blocks, luma: luma)
                + alignmentCost(d - Vec2(0, s), blocks: blocks, luma: luma)) / 2
        return max(x, y) >= Self.basinRatio * cost
    }

    /// This frame's jump candidates (see `align`) and the cheapest cost found.
    private mutating func jumpCandidates(
        blocks: [Int], luma: LumaImage, still: Float, explained: Float, count: Int
    ) -> (candidates: [(d: Vec2, cost: Float)], best: Float) {
        let c = configuration
        let r = c.alignSearch
        var grid: [(d: Vec2, cost: Float)] = []
        for dy in Swift.stride(from: -r, through: r, by: 4) {
            for dx in Swift.stride(from: -r, through: r, by: 4) where dx != 0 || dy != 0 {
                let d = Vec2(Double(dx), Double(dy))
                grid.append((d, alignmentCost(d, blocks: blocks, luma: luma)))
            }
        }
        let enough = explained - max(c.alignHysteresis * explained, c.minJumpGain * Float(count))
        var seeds: [(d: Vec2, cost: Float)] = []
        for g in grid.sorted(by: { $0.cost < $1.cost }) where g.cost < still {
            guard seeds.count < Self.jumpSeeds else { break }
            if seeds.allSatisfy({ $0.d.distance(to: g.d) >= Self.seedSpacing }) { seeds.append(g) }
        }
        var candidates: [(d: Vec2, cost: Float)] = []
        var bestCost = explained
        for seed in seeds {
            var best = seed
            for spacing in [2.0, 1.0] {
                let center = best.d
                for dy in -1...1 {
                    for dx in -1...1 where dx != 0 || dy != 0 {
                        let d = center + Vec2(Double(dx), Double(dy)) * spacing
                        let cost = alignmentCost(d, blocks: blocks, luma: luma)
                        if cost < best.cost { best = (d, cost) }
                    }
                }
            }
            bestCost = min(bestCost, best.cost)
            if best.d.length >= 2, best.cost <= enough { candidates.append(best) }
        }
        // Not much worse than the frame's best one, and in a basin of its own (a wrong shift is on the plateau where
        // nothing fits: moving it changes little).
        candidates.removeAll { $0.cost > Self.candidateSpread * bestCost }
        var kept: [(d: Vec2, cost: Float)] = []
        for candidate in candidates where isBasin(at: candidate.d, cost: candidate.cost, blocks: blocks, luma: luma) {
            kept.append(candidate)
        }
        return (kept, bestCost)
    }

    /// Adds this frame's candidates to the recent ones and applies a jump once a cluster of them wins (see
    /// `jumpVotes`); returns whether it did.
    private mutating func vote(
        _ candidates: [(d: Vec2, cost: Float)], blocks: [Int], luma: LumaImage, explained: Float
    ) -> Bool {
        let now = frameNumber
        recentJumps.removeAll { now - $0.frame > Int32(Self.jumpWindow) }
        for candidate in candidates {
            var delta = candidate.d
            for _ in 0..<max(configuration.alignIterations, 0) {
                let step = lucasKanadeStep(delta, blocks: blocks, luma: luma).step
                delta += step
                if step.length < 0.01 { break }
            }
            let gain = 1 - candidate.cost / max(explained, 1e-9)
            recentJumps.append(JumpCandidate(frame: now, target: pageDrift + delta, gain: gain))
        }
        // Clusters of agreeing targets (one per frame), scored by their total gain.
        var winner: (members: Int, score: Float, center: Vec2)?
        var clusters: [(score: Float, center: Vec2)] = []
        for anchor in recentJumps {
            var agreeing: [JumpCandidate] = []
            for e in recentJumps where e.target.distance(to: anchor.target) <= Self.jumpAgreement {
                if let i = agreeing.firstIndex(where: { $0.frame == e.frame }) {
                    let closer = e.target.distance(to: anchor.target) < agreeing[i].target.distance(to: anchor.target)
                    if closer { agreeing[i] = e }
                } else {
                    agreeing.append(e)
                }
            }
            let score = agreeing.reduce(Float(0)) { $0 + $1.gain }
            let center = agreeing.reduce(Vec2.zero) { $0 + $1.target } / Double(max(agreeing.count, 1))
            clusters.append((score, center))
            if score > (winner?.score ?? -Float.infinity) { winner = (agreeing.count, score, center) }
        }
        guard let best = winner, best.members >= Self.jumpVotes else { return false }
        // The strongest rival: the best cluster centered away from the winner's.
        var rival: Float = 0
        for cluster in clusters where cluster.center.distance(to: best.center) > 2 * Self.jumpAgreement {
            rival = max(rival, cluster.score)
        }
        guard best.score >= Self.dominance * rival else { return false }
        pageDrift = best.center
        recentJumps.removeAll()
        return true
    }

    /// How far apart the fine shifts of the points left and right of their median are, along the directions both
    /// halves constrain (infinite when a half constrains nothing).
    private mutating func splitDisagreement(blocks: [Int], luma: LumaImage) -> Double {
        guard blocks.count >= 4 else { return 0 }
        let xs = blocks.map { alignPoints.image[alignPoints.blockStart[$0]].x }.sorted()
        let median = xs[xs.count / 2]
        var left: [Int] = []
        var right: [Int] = []
        for b in blocks {
            if alignPoints.image[alignPoints.blockStart[b]].x < median { left.append(b) } else { right.append(b) }
        }
        let a = fineShift(blocks: left, luma: luma)
        let b = fineShift(blocks: right, luma: luma)
        guard a.points > 0, b.points > 0 else { return .infinity }
        let minEigen = configuration.minAlignEigen
        let ea = Self.eigen(a.sxx, a.sxy, a.syy)
        let eb = Self.eigen(b.sxx, b.sxy, b.syy)
        let ta = minEigen * Double(a.points)
        let tb = minEigen * Double(b.points)
        guard ea.l1 >= ta, eb.l1 >= tb else { return .infinity }
        let d = a.shift - b.shift
        let fullA = ea.l2 >= ta
        let fullB = eb.l2 >= tb
        if fullA && fullB { return d.length }
        // One of them constrains a single direction: compare along it.
        return abs(d.dot(fullA ? eb.v1 : ea.v1))
    }

    /// Eigenvalues (descending) and unit eigenvectors of the symmetric matrix [[xx, xy], [xy, yy]].
    static func eigen(_ xx: Double, _ xy: Double, _ yy: Double) -> (l1: Double, v1: Vec2, l2: Double, v2: Vec2) {
        let trace = xx + yy
        let det = xx * yy - xy * xy
        let disc = max(trace * trace / 4 - det, 0).squareRoot()
        let l1 = trace / 2 + disc
        let l2 = trace / 2 - disc
        var v1 = Vec2(xy, l1 - xx)
        if v1.length < 1e-12 { v1 = xx >= yy ? Vec2(1, 0) : Vec2(0, 1) }
        v1 = v1.normalized
        return (l1, v1, l2, v1.perpendicular)
    }

    /// The page drift at tile `t` (page → desk raster pixels): the translation plus the linear deformation at the
    /// tile's center.
    func baseDrift(_ t: Int) -> Vec2 {
        guard pageLinear != .zero, tileColumns > 0 else { return pageDrift }
        let size = Double(configuration.tileSize)
        let cx = (Double(t % tileColumns) + 0.5) * size
        let cy = (Double(t / tileColumns) + 0.5) * size
        return driftAt(Vec2(cx, cy))
    }

    /// The page drift at page raster point `p`.
    func driftAt(_ p: Vec2) -> Vec2 {
        guard pageLinear != .zero else { return pageDrift }
        let u = (p.x - Double(rasterW) / 2) / Self.linearScale
        let v = (p.y - Double(rasterH) / 2) / Self.linearScale
        let l = pageLinear
        return pageDrift + Vec2(l[0] * u + l[1] * v, l[2] * u + l[3] * v)
    }

    /// Lucas–Kanade from no change over `blocks` (see `align`).
    private mutating func fineShift(blocks: [Int], luma: LumaImage) -> FineShift {
        var result = FineShift()
        for _ in 0..<max(configuration.alignIterations, 0) {
            let step = lucasKanadeStep(result.shift, blocks: blocks, luma: luma)
            result.shift += step.step
            result.sxx = step.sxx
            result.sxy = step.sxy
            result.syy = step.syy
            result.points = step.points
            if step.step.length < 0.01 { break }
        }
        return result
    }

    /// Two Gauss–Newton steps of the page's translation and linear deformation from no change over `blocks`, damped
    /// (see `linearDamping`: points close together say little about the deformation).
    private mutating func affineStep(blocks: [Int], luma: LumaImage) -> (shift: Vec2, linear: SIMD4<Double>) {
        var t = Vec2.zero
        var l = SIMD4<Double>.zero
        let clamp = Self.alignResidualClamp
        let starts = alignPoints.blockStart
        var a = [Double](repeating: 0, count: 36)
        var b = [Double](repeating: 0, count: 6)
        for _ in 0..<2 {
            alignmentResiduals(t, blocks: blocks, luma: luma, linear: l)
            // The normal equations' upper triangle (j = (gx, gy, gx u, gx v, gy u, gy v)) and right-hand side.
            var s00 = 0.0, s01 = 0.0, s02 = 0.0, s03 = 0.0, s04 = 0.0, s05 = 0.0
            var s11 = 0.0, s12 = 0.0, s13 = 0.0, s14 = 0.0, s15 = 0.0
            var s22 = 0.0, s23 = 0.0, s24 = 0.0, s25 = 0.0
            var s33 = 0.0, s34 = 0.0, s35 = 0.0
            var s44 = 0.0, s45 = 0.0, s55 = 0.0
            var b0 = 0.0, b1 = 0.0, b2 = 0.0, b3 = 0.0, b4 = 0.0, b5 = 0.0
            var n = 0
            let points = alignPoints
            points.residual.withUnsafeBufferPointer { res in
                for k in blocks {
                    for i in starts[k]..<starts[k + 1] {
                        let raw = res[i]
                        guard !raw.isNaN else { continue }
                        let r = Double(min(max(raw, -clamp), clamp))
                        let j0 = Double(points.gx[i])
                        let j1 = Double(points.gy[i])
                        let u = Double(points.u[i])
                        let v = Double(points.v[i])
                        let j2 = j0 * u
                        let j3 = j0 * v
                        let j4 = j1 * u
                        let j5 = j1 * v
                        s00 += j0 * j0
                        s01 += j0 * j1
                        s02 += j0 * j2
                        s03 += j0 * j3
                        s04 += j0 * j4
                        s05 += j0 * j5
                        s11 += j1 * j1
                        s12 += j1 * j2
                        s13 += j1 * j3
                        s14 += j1 * j4
                        s15 += j1 * j5
                        s22 += j2 * j2
                        s23 += j2 * j3
                        s24 += j2 * j4
                        s25 += j2 * j5
                        s33 += j3 * j3
                        s34 += j3 * j4
                        s35 += j3 * j5
                        s44 += j4 * j4
                        s45 += j4 * j5
                        s55 += j5 * j5
                        b0 -= j0 * r
                        b1 -= j1 * r
                        b2 -= j2 * r
                        b3 -= j3 * r
                        b4 -= j4 * r
                        b5 -= j5 * r
                        n += 1
                    }
                }
            }
            a = [
                s00, s01, s02, s03, s04, s05, s01, s11, s12, s13, s14, s15, s02, s12, s22, s23, s24, s25, s03, s13, s23,
                s33, s34, s35, s04, s14, s24, s34, s44, s45, s05, s15, s25, s35, s45, s55,
            ]
            b = [b0, b1, b2, b3, b4, b5]
            guard n > 0 else { break }
            for p in 0..<6 {
                var damping = Self.translationDamping
                if p >= 2 { damping = p == 2 || p == 4 ? Self.linearDamping : Self.verticalDamping }
                a[p * 6 + p] += damping * Double(n)
            }
            guard let x = Self.solve(a, b, 6) else { break }
            var dt = Vec2(x[0], x[1])
            if dt.length > 1 { dt /= dt.length }
            let lm = Self.maxLinearStep
            let dl = SIMD4<Double>(
                min(max(x[2], -lm), lm), min(max(x[3], -lm), lm), min(max(x[4], -lm), lm), min(max(x[5], -lm), lm))
            t += dt
            l += dl
        }
        return (t, l)
    }

    /// Solves the n×n system `a` x = `b` (row-major; Gaussian elimination with partial pivoting), nil when singular.
    static func solve(_ a: [Double], _ b: [Double], _ n: Int) -> [Double]? {
        var m = a
        var y = b
        for col in 0..<n {
            var pivot = col
            for r in (col + 1)..<n where abs(m[r * n + col]) > abs(m[pivot * n + col]) { pivot = r }
            guard abs(m[pivot * n + col]) > 1e-15 else { return nil }
            if pivot != col {
                for k in 0..<n { m.swapAt(col * n + k, pivot * n + k) }
                y.swapAt(col, pivot)
            }
            for r in (col + 1)..<n {
                let f = m[r * n + col] / m[col * n + col]
                guard f != 0 else { continue }
                for k in col..<n { m[r * n + k] -= f * m[col * n + k] }
                y[r] -= f * y[col]
            }
        }
        var x = [Double](repeating: 0, count: n)
        for r in Swift.stride(from: n - 1, through: 0, by: -1) {
            var sum = y[r]
            for k in (r + 1)..<n { sum -= m[r * n + k] * x[k] }
            x[r] = sum / m[r * n + r]
        }
        return x
    }

    /// Collects this frame's alignment points (see `align`), each tile's at its own drift; the page-wide estimate uses
    /// at most `maxAlignPoints` of them (every k-th block).
    private mutating func gatherAlignPoints(
        tiles: [Int], frame: FrameInput, mapping: any DeskMapping, nearOccluders: Occluders, pen: Vec2?,
        freshRadius: Double
    ) {
        alignPoints.removeAll()
        let c = configuration
        let w = rasterW
        let h = rasterH
        let size = c.tileSize
        let imageSize = frame.image.size
        let fresh2 = freshRadius * freshRadius
        let penX = pen?.x ?? -1e9
        let penY = pen?.y ?? -1e9
        let minGradient = c.minAlignGradient
        let table = Self.logTable
        let centerX = Double(w) / 2
        let centerY = Double(h) / 2
        for t in tiles {
            let x0 = (t % tileColumns) * size
            let y0 = (t / tileColumns) * size
            let x1 = min(x0 + size, w)
            let y1 = min(y0 + size, h)
            let shift = baseDrift(t)
            func image(_ x: Double, _ y: Double) -> Vec2 {
                let desk = Vec2((x + shift.x) / Double(w), (y + shift.y) / Double(h))
                return mapping.imagePoint(fromDesk: desk) * imageSize
            }
            let c00 = image(Double(x0), Double(y0))
            let jx = (image(Double(x0 + size), Double(y0)) - c00) / Double(size)
            let jy = (image(Double(x0), Double(y0 + size)) - c00) / Double(size)
            let box = (c00, c00 + jx * Double(size), c00 + jy * Double(size), c00 + (jx + jy) * Double(size))
            let lo = Vec2(
                min(min(box.0.x, box.1.x), min(box.2.x, box.3.x)), min(min(box.0.y, box.1.y), min(box.2.y, box.3.y)))
            let hi = Vec2(
                max(max(box.0.x, box.1.x), max(box.2.x, box.3.x)), max(max(box.0.y, box.1.y), max(box.2.y, box.3.y)))
            let occ = nearOccluders.near(lo, hi)
            let open = occ.isEmpty
            // Points are grouped in small blocks, each with its own mean residual removed: a block is small enough
            // that illumination (hand shadows, the lamp's falloff) is about constant over it.
            let block = Self.alignBlock
            pixels.withUnsafeBufferPointer { px in
                for by in Swift.stride(from: y0, to: y1, by: block) {
                    for bx in Swift.stride(from: x0, to: x1, by: block) {
                        let start = alignPoints.count
                        for y in Swift.stride(from: max(by, 1), to: min(by + block, y1, h - 1), by: 2) {
                            for x in Swift.stride(from: max(bx, 1), to: min(bx + block, x1, w - 1), by: 2) {
                                let ex = Double(x) + 0.5 - penX
                                let ey = Double(y) + 0.5 - penY
                                guard ex * ex + ey * ey > fresh2 else { continue }
                                let g = y * w + x
                                let s0 = px[g].structure
                                let sl = px[g - 1].structure
                                let sr = px[g + 1].structure
                                let su = px[g - w].structure
                                let sd = px[g + w].structure
                                guard s0 > 0, sl > 0, sr > 0, su > 0, sd > 0 else { continue }
                                let gx = (table[Int(sr)] - table[Int(sl)]) / 2
                                let gy = (table[Int(sd)] - table[Int(su)]) / 2
                                guard gx * gx + gy * gy >= minGradient * minGradient else { continue }
                                let fx = Double(x - x0) + 0.5
                                let fy = Double(y - y0) + 0.5
                                let p = c00 + jx * fx + jy * fy
                                guard open || !occ.covers(p) else { continue }
                                alignPoints.image.append(p)
                                alignPoints.jx.append(jx)
                                alignPoints.jy.append(jy)
                                alignPoints.e.append(table[Int(s0)])
                                alignPoints.gx.append(gx)
                                alignPoints.gy.append(gy)
                                alignPoints.u.append(Float((Double(x) + 0.5 - centerX) / Self.linearScale))
                                alignPoints.v.append(Float((Double(y) + 0.5 - centerY) / Self.linearScale))
                            }
                        }
                        if alignPoints.count - start >= Self.minBlockPoints {
                            alignPoints.blockStart.append(start)
                        } else {
                            alignPoints.truncate(to: start)
                        }
                    }
                }
            }
        }
        let total = alignPoints.count
        alignPoints.blockStart.append(total)
        // The page-wide estimate keeps every k-th block to stay within the budget.
        let limit = max(c.maxAlignPoints, 1)
        let step = total > limit ? (total + limit - 1) / limit : 1
        for k in Swift.stride(from: 0, to: alignPoints.blockCount, by: step) {
            alignPoints.globalBlocks.append(k)
            alignPoints.globalCount += alignPoints.blockStart[k + 1] - alignPoints.blockStart[k]
        }
        if alignPoints.residual.count < total {
            alignPoints.residual = [Float](repeating: 0, count: total)
        }
    }

    /// Residuals log(frame) − structure − block mean of the points of `blocks` into `alignPoints.residual` (NaN
    /// off-frame), at drift change `d` (from the gather drift) plus the linear deformation change `linear`.
    private mutating func alignmentResiduals(
        _ d: Vec2, blocks: [Int], luma: LumaImage, linear: SIMD4<Double> = .zero
    ) {
        let iw = luma.width
        let ih = luma.height
        let maxX = Double(iw - 1)
        let maxY = Double(ih - 1)
        let table = Self.logTable
        let starts = alignPoints.blockStart
        let deformed = linear != .zero
        luma.pixels.withUnsafeBufferPointer { px in
            for k in blocks {
                var sum: Float = 0
                var n = 0
                for i in starts[k]..<starts[k + 1] {
                    var o = d
                    if deformed {
                        let u = Double(alignPoints.u[i])
                        let v = Double(alignPoints.v[i])
                        o += Vec2(linear[0] * u + linear[1] * v, linear[2] * u + linear[3] * v)
                    }
                    let p = alignPoints.image[i] + alignPoints.jx[i] * o.x + alignPoints.jy[i] * o.y
                    let ix = p.x - 0.5
                    let iy = p.y - 0.5
                    guard ix >= 0, iy >= 0, ix <= maxX, iy <= maxY else {
                        alignPoints.residual[i] = .nan
                        continue
                    }
                    let xa = Int(ix)
                    let ya = Int(iy)
                    let xb = min(xa + 1, iw - 1)
                    let yb = min(ya + 1, ih - 1)
                    let tx = Float(ix - Double(xa))
                    let ty = Float(iy - Double(ya))
                    let a = Float(px[ya * iw + xa])
                    let b = Float(px[ya * iw + xb])
                    let cc = Float(px[yb * iw + xa])
                    let dd = Float(px[yb * iw + xb])
                    let top = a + (b - a) * tx
                    let bottom = cc + (dd - cc) * tx
                    let value = top + (bottom - top) * ty
                    let r = table[min(Int(value + 0.5), 255)] - alignPoints.e[i]
                    alignPoints.residual[i] = r
                    sum += r
                    n += 1
                }
                guard n > 0 else { continue }
                let mean = sum / Float(n)
                for i in starts[k]..<starts[k + 1] where !alignPoints.residual[i].isNaN {
                    alignPoints.residual[i] -= mean
                }
            }
        }
    }

    /// Robust alignment cost of `blocks` at drift change `d`: Σ min(r², clamp²), off-frame points at the clamp.
    private mutating func alignmentCost(_ d: Vec2, blocks: [Int], luma: LumaImage) -> Float {
        alignmentResiduals(d, blocks: blocks, luma: luma)
        let clamp2 = Self.alignResidualClamp * Self.alignResidualClamp
        let starts = alignPoints.blockStart
        var cost: Float = 0
        for k in blocks {
            for i in starts[k]..<starts[k + 1] {
                let r = alignPoints.residual[i]
                cost += r.isNaN ? clamp2 : min(r * r, clamp2)
            }
        }
        return cost
    }

    /// One Lucas–Kanade step of `blocks` from drift change `d` (see `align`), with the normal matrix it solved.
    private mutating func lucasKanadeStep(_ d: Vec2, blocks: [Int], luma: LumaImage) -> (
        step: Vec2, points: Int, sxx: Double, sxy: Double, syy: Double
    ) {
        alignmentResiduals(d, blocks: blocks, luma: luma)
        let clamp = Self.alignResidualClamp
        let starts = alignPoints.blockStart
        var sxx = 0.0
        var sxy = 0.0
        var syy = 0.0
        var sxr = 0.0
        var syr = 0.0
        var n = 0
        for k in blocks {
            for i in starts[k]..<starts[k + 1] {
                let raw = alignPoints.residual[i]
                guard !raw.isNaN else { continue }
                let r = Double(min(max(raw, -clamp), clamp))
                let gx = Double(alignPoints.gx[i])
                let gy = Double(alignPoints.gy[i])
                sxx += gx * gx
                sxy += gx * gy
                syy += gy * gy
                sxr += gx * r
                syr += gy * r
                n += 1
            }
        }
        guard n > 0 else { return (.zero, 0, 0, 0, 0) }
        let e = Self.eigen(sxx, sxy, syy)
        let b = Vec2(sxr, syr)
        let minEigen = configuration.minAlignEigen * Double(n)
        var step = Vec2.zero
        if e.l1 >= minEigen { step -= e.v1 * (e.v1.dot(b) / e.l1) }
        if e.l2 >= minEigen { step -= e.v2 * (e.v2.dot(b) / e.l2) }
        let length = step.length
        if length > 1 { step /= length }
        return (step, n, sxx, sxy, syy)
    }
}
