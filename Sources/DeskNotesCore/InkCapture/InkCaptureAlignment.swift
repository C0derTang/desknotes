import Foundation

extension InkCapture {
    /// This frame's alignment points: page structure samples (frozen log luma and its gradient per raster pixel) and
    /// where they fall in the frame at the current drift, grouped by tile (`tileStart`).
    struct AlignPoints {
        /// Image pixel position at the current drift, and image pixels per raster pixel along x and y (the tile's).
        var image: [Vec2] = []
        var jx: [Vec2] = []
        var jy: [Vec2] = []
        /// Log structure luma and its gradient (per raster pixel).
        var e: [Float] = []
        var gx: [Float] = []
        var gy: [Float] = []
        /// Index of each block's first point (plus the total count at the end).
        var tileStart: [Int] = []
        /// Scratch: residuals of one evaluation (NaN = off-frame).
        var residual: [Float] = []

        var count: Int { e.count }

        /// Drops the points from index `n` on.
        mutating func truncate(to n: Int) {
            image.removeLast(image.count - n)
            jx.removeLast(jx.count - n)
            jy.removeLast(jy.count - n)
            e.removeLast(e.count - n)
            gx.removeLast(gx.count - n)
            gy.removeLast(gy.count - n)
        }

        mutating func removeAll() {
            image.removeAll(keepingCapacity: true)
            jx.removeAll(keepingCapacity: true)
            jy.removeAll(keepingCapacity: true)
            e.removeAll(keepingCapacity: true)
            gx.removeAll(keepingCapacity: true)
            gy.removeAll(keepingCapacity: true)
            tileStart.removeAll(keepingCapacity: true)
        }
    }

    /// Log luma per 8-bit level (floored at 4).
    static let logTable: [Float] = (0...255).map { log(Float(max($0, 4))) }

    /// Alignment block edge (raster pixels) and the fewest points a block needs.
    static let alignBlock = 8
    static let minBlockPoints = 3

    /// Grid shifts whose cost is within this fraction of (no change − best) above the best count as equally good.
    static let flatTolerance: Float = 0.02

    /// A jump needs the frame's cost per point at no change at least this many times the recent level of the best
    /// alignment's (`stillLevel`, an average updated at `stillLevelRate` per frame).
    static let jumpSurge: Float = 2
    static let stillLevelRate: Float = 0.1

    /// A jump is applied once this many frames within the last `jumpWindow` found targets within `jumpAgreement` raster
    /// pixels of each other.
    static let jumpVotes = 3
    static let jumpWindow = 6
    static let jumpAgreement = 1.5

    /// Largest |log residual| one alignment point contributes.
    static let alignResidualClamp: Float = 0.2

    /// Updates the page drift for this frame, before its tiles are judged; returns whether it moved by more than
    /// `settleStep` (the page jumped or slid fast).
    ///
    /// Points: every other pixel of the `tiles` whose frozen structure (rules, margin, holes, old and captured ink) has
    /// a gradient, away from hands and the pen (`nearOccluders`) and from the fresh ink around the pen (`pen`, page
    /// raster, within `freshRadius`). The cost of a shift is the robust (clamped) sum of squared log-luma residuals
    /// frame − structure, each small block's mean residual removed (shadows and exposure scale luma, so they cancel in log).
    /// 1. Coarse: shifts within ±`alignSearch` in steps of 4, then steps of 2 and 1 around the best; kept (a *jump*)
    ///    when at least `alignHysteresis` cheaper than no change.
    ///    A jump is applied only once `jumpVotes` recent frames found the same target.
    /// 2. Fine: `alignIterations` Lucas–Kanade steps δ = −A⁻¹ b (A = Σ g gᵀ, b = Σ g r), restricted to the directions
    ///    the points constrain (eigenvalue ≥ `minAlignEigen` per point: rules only fix the vertical), each at most a
    ///    pixel; without a jump only `fineGain` of the result is applied (fine tracking is noisy).
    mutating func align(
        tiles: [Int], frame: FrameInput, mapping: any DeskMapping, nearOccluders: Occluders, pen: Vec2?,
        freshRadius: Double
    ) -> Bool {
        let c = configuration
        guard c.alignSearch > 0 else { return false }
        gatherAlignPoints(
            tiles: tiles, frame: frame, mapping: mapping, nearOccluders: nearOccluders, pen: pen,
            freshRadius: freshRadius)
        guard alignPoints.count >= max(c.minAlignPoints, 1) else { return false }
        let luma = frame.luma
        let still = alignmentCost(Vec2.zero, luma: luma)
        // Coarse to fine: a grid of step 4 over ±alignSearch, then steps of 2 and 1 around the best. Among grid shifts
        // nearly as good as the best, the smallest wins: along a direction the page does not constrain (rules only fix
        // the vertical) the cost is flat, and the page should not wander along it.
        let r = c.alignSearch
        var grid: [(d: Vec2, cost: Float)] = [(Vec2.zero, still)]
        for dy in Swift.stride(from: -r, through: r, by: 4) {
            for dx in Swift.stride(from: -r, through: r, by: 4) where dx != 0 || dy != 0 {
                let d = Vec2(Double(dx), Double(dy))
                grid.append((d, alignmentCost(d, luma: luma)))
            }
        }
        let lowest = grid.map(\.cost).min() ?? still
        let tolerance = lowest + Self.flatTolerance * max(still - lowest, 0) + 1e-6
        var best = Vec2.zero
        var bestCost = still
        var bestLength = Double.infinity
        for g in grid where g.cost <= tolerance && g.d.length < bestLength {
            best = g.d
            bestCost = g.cost
            bestLength = g.d.length
        }
        for spacing in [2.0, 1.0] {
            let center = best
            for dy in -1...1 {
                for dx in -1...1 where dx != 0 || dy != 0 {
                    let d = center + Vec2(Double(dx), Double(dy)) * spacing
                    let cost = alignmentCost(d, luma: luma)
                    if cost < bestCost {
                        bestCost = cost
                        best = d
                    }
                }
            }
        }
        // A jump: at least 2 pixels (closer is the fine step's job), clearly cheaper than no change both relative to it
        // and per point (a near-blank view gives tiny, noisy costs).
        let gain = still - bestCost
        let perPoint = c.minJumpGain * Float(alignPoints.count)
        // Only when the frame suddenly stopped matching the page (its cost per point well above the recent level): a
        // standing mismatch (a pen lying on the page, a shadow) is not a jump.
        // The recent level is that of the best alignment found (not of no change), so it does not adapt to a frame
        // that is simply misaligned.
        let level = still / Float(alignPoints.count)
        let sudden = level >= Self.jumpSurge * stillLevel
        let bestLevel = bestCost / Float(alignPoints.count)
        stillLevel += (bestLevel - stillLevel) * Self.stillLevelRate
        let jumped = sudden && best.length >= 2 && gain >= c.alignHysteresis * still && gain >= perPoint
        var delta = jumped ? best : Vec2.zero
        for _ in 0..<max(c.alignIterations, 0) {
            let step = lucasKanadeStep(delta, luma: luma)
            delta += step
            if step.length < 0.01 { break }
        }
        if jumped {
            // A jump is applied once `jumpVotes` of the frames within `jumpWindow` found the same target (a passing
            // shadow, the other hand leaving, or a change in which tiles are seen can fake one on a frame); frames
            // that found an unconfirmed jump are not judged.
            let target = pageDrift + delta
            let now = frameNumber
            jumpCandidates.removeAll { now - $0.frame > Int32(Self.jumpWindow) }
            jumpCandidates.append((now, target))
            pendingJumpFrame = now
            let agreeing = jumpCandidates.filter { $0.target.distance(to: target) <= Self.jumpAgreement }
            guard agreeing.count >= Self.jumpVotes else { return false }
            pageDrift = agreeing.reduce(Vec2.zero) { $0 + $1.target } / Double(agreeing.count)
            jumpCandidates.removeAll()
            return true
        }
        // Fine tracking alone is noisy (a few tenths of a pixel per frame on a still page, more on real frames, whose
        // page also bends): smooth it.
        delta *= c.fineGain
        pageDrift += delta
        return delta.length > c.settleStep
    }

    /// Collects this frame's alignment points (see `align`), at most `maxAlignPoints` (strided).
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
        for t in tiles {
            let x0 = (t % tileColumns) * size
            let y0 = (t / tileColumns) * size
            let x1 = min(x0 + size, w)
            let y1 = min(y0 + size, h)
            func image(_ x: Double, _ y: Double) -> Vec2 {
                let desk = Vec2((x + pageDrift.x) / Double(w), (y + pageDrift.y) / Double(h))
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
                            }
                        }
                        if alignPoints.count - start >= Self.minBlockPoints {
                            alignPoints.tileStart.append(start)
                        } else {
                            alignPoints.truncate(to: start)
                        }
                    }
                }
            }
        }
        // Keep every k-th block to stay within the budget.
        let limit = max(c.maxAlignPoints, 1)
        let total = alignPoints.count
        if total > limit {
            let step = (total + limit - 1) / limit
            var kept = AlignPoints()
            let starts = alignPoints.tileStart + [total]
            for k in Swift.stride(from: 0, to: starts.count - 1, by: step) {
                kept.tileStart.append(kept.count)
                for i in starts[k]..<starts[k + 1] {
                    kept.image.append(alignPoints.image[i])
                    kept.jx.append(alignPoints.jx[i])
                    kept.jy.append(alignPoints.jy[i])
                    kept.e.append(alignPoints.e[i])
                    kept.gx.append(alignPoints.gx[i])
                    kept.gy.append(alignPoints.gy[i])
                }
            }
            kept.residual = alignPoints.residual
            alignPoints = kept
        }
        alignPoints.tileStart.append(alignPoints.count)
        if alignPoints.residual.count < alignPoints.count {
            alignPoints.residual = [Float](repeating: 0, count: alignPoints.count)
        }
    }

    /// Residuals log(frame) − structure − tile mean at drift change `d` into `alignPoints.residual` (NaN off-frame).
    private mutating func alignmentResiduals(_ d: Vec2, luma: LumaImage) {
        let iw = luma.width
        let ih = luma.height
        let maxX = Double(iw - 1)
        let maxY = Double(ih - 1)
        let table = Self.logTable
        let starts = alignPoints.tileStart
        luma.pixels.withUnsafeBufferPointer { px in
            for k in 0..<(starts.count - 1) {
                var sum: Float = 0
                var n = 0
                for i in starts[k]..<starts[k + 1] {
                    let p = alignPoints.image[i] + alignPoints.jx[i] * d.x + alignPoints.jy[i] * d.y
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
                    let v = top + (bottom - top) * ty
                    let r = table[min(Int(v + 0.5), 255)] - alignPoints.e[i]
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

    /// Robust alignment cost at drift change `d`: Σ min(r², clamp²), off-frame points at the clamp.
    private mutating func alignmentCost(_ d: Vec2, luma: LumaImage) -> Float {
        alignmentResiduals(d, luma: luma)
        let clamp2 = Self.alignResidualClamp * Self.alignResidualClamp
        var cost: Float = 0
        for r in alignPoints.residual.prefix(alignPoints.count) {
            cost += r.isNaN ? clamp2 : min(r * r, clamp2)
        }
        return cost
    }

    /// One Lucas–Kanade step from drift change `d` (see `align`).
    private mutating func lucasKanadeStep(_ d: Vec2, luma: LumaImage) -> Vec2 {
        alignmentResiduals(d, luma: luma)
        let clamp = Self.alignResidualClamp
        var sxx = 0.0
        var sxy = 0.0
        var syy = 0.0
        var sxr = 0.0
        var syr = 0.0
        var n = 0
        for i in 0..<alignPoints.count {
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
        guard n > 0 else { return .zero }
        // Eigen-decomposition of the symmetric 2×2 matrix [[sxx, sxy], [sxy, syy]].
        let trace = sxx + syy
        let det = sxx * syy - sxy * sxy
        let disc = max(trace * trace / 4 - det, 0).squareRoot()
        let l1 = trace / 2 + disc
        let l2 = trace / 2 - disc
        var v1 = Vec2(sxy, l1 - sxx)
        if v1.length < 1e-12 { v1 = sxx >= syy ? Vec2(1, 0) : Vec2(0, 1) }
        v1 = v1.normalized
        let v2 = v1.perpendicular
        let b = Vec2(sxr, syr)
        let minEigen = configuration.minAlignEigen * Double(n)
        var step = Vec2.zero
        if l1 >= minEigen { step -= v1 * (v1.dot(b) / l1) }
        if l2 >= minEigen { step -= v2 * (v2.dot(b) / l2) }
        let length = step.length
        if length > 1 { step /= length }
        return step
    }
}
