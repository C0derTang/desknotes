import Foundation

extension InkCapture {
    /// 8-neighborhood offsets.
    static let neighbors = [(-1, -1), (0, -1), (1, -1), (-1, 0), (1, 0), (-1, 1), (0, 1), (1, 1)]

    /// Per-frame inputs shared by every tile.
    struct TileContext {
        var frame: FrameInput
        var mapping: any DeskMapping
        var occluders: Occluders
        var now: Int32
        /// The pen on the page (page raster pixels), and how far from it a reading must be to confirm ink.
        var pen: Vec2?
        var confirmRadius: Double
        /// The occluders grown by the alignment clearance: frame samples this close to a hand or the pen (their
        /// edges, the pen's shadow) are not used for alignment.
        var nearOccluders: Occluders
    }

    /// Samples and judges tile `t` (page raster) and adds its drift evidence; returns whether any ink was captured.
    mutating func processTile(_ t: Int, _ context: TileContext, credits: inout [Int: Int]) -> Bool {
        let c = configuration
        let w = c.rasterWidth
        let h = c.rasterHeight
        let size = c.tileSize
        let d = c.ridgeDistance
        let s = c.slack
        let now = context.now
        let x0 = (t % tileColumns) * size
        let y0 = (t / tileColumns) * size
        let x1 = min(x0 + size, w)
        let y1 = min(y0 + size, h)
        // Sampled region, page coordinates: the tile grown by the ridge span and the slack.
        let m = d + s
        let ox = x0 - m
        let oy = y0 - m
        let sw = x1 - x0 + 2 * m
        let sh = y1 - y0 + 2 * m
        sampleRegion(
            originX: Double(ox) + pageDrift.x, originY: Double(oy) + pageDrift.y, width: sw, height: sh,
            context: context)
        accumulateAlignment(
            x0: x0, y0: y0, x1: x1, y1: y1, originX: ox, originY: oy, stride: sw, height: sh, context: context)
        // The current frame at page pixel (x, y) is current[(y - oy) * sw + x - ox].

        // First sight initializes the reference (tile grown by ridge span + slack, inside the raster).
        let ix0 = max(x0 - d - s, 0)
        let iy0 = max(y0 - d - s, 0)
        let ix1 = min(x1 + d + s, w)
        let iy1 = min(y1 + d + s, h)
        current.withUnsafeBufferPointer { cur in
            pixels.withUnsafeMutableBufferPointer { px in
                for y in iy0..<iy1 {
                    for x in ix0..<ix1 where px[y * w + x].reference < 0 {
                        let v = cur[(y - oy) * sw + x - ox]
                        if v >= 0 { px[y * w + x].reference = v }
                    }
                }
            }
        }

        // Ratio image over the tile grown by the ridge span: current / darkest reference within the slack.
        let qx0 = max(x0 - d, 0)
        let qy0 = max(y0 - d, 0)
        let qx1 = min(x1 + d, w)
        let qy1 = min(y1 + d, h)
        let qw = qx1 - qx0
        let qh = qy1 - qy0
        let ry0 = max(qy0 - s, 0)
        let ry1 = min(qy1 + s, h)
        pixels.withUnsafeBufferPointer { px in
            minRows.withUnsafeMutableBufferPointer { out in
                for y in ry0..<ry1 {
                    let row = y * w
                    for i in 0..<qw {
                        let x = qx0 + i
                        var lowest = Float.greatestFiniteMagnitude
                        for k in max(x - s, 0)...min(x + s, w - 1) {
                            let v = px[row + k].reference
                            if v < 0 {
                                lowest = -1
                                break
                            }
                            lowest = min(lowest, v)
                        }
                        out[(y - ry0) * qw + i] = lowest
                    }
                }
            }
        }
        current.withUnsafeBufferPointer { cur in
            minRows.withUnsafeBufferPointer { rows in
                ratio.withUnsafeMutableBufferPointer { q in
                    for j in 0..<qh {
                        let y = qy0 + j
                        let r0 = max(y - s, 0) - ry0
                        let r1 = min(y + s, h - 1) - ry0
                        for i in 0..<qw {
                            let x = qx0 + i
                            let v = cur[(y - oy) * sw + x - ox]
                            var lowest = Float.greatestFiniteMagnitude
                            for r in r0...r1 {
                                let b = rows[r * qw + i]
                                if b < 0 {
                                    lowest = -1
                                    break
                                }
                                lowest = min(lowest, b)
                            }
                            q[j * qw + i] = v < 0 || lowest < 0 ? -1 : v / max(lowest, 4)
                        }
                    }
                }
            }
        }

        // Judge the tile's pixels.
        let bx0 = max(x0, d)
        let by0 = max(y0, d)
        let bx1 = min(x1, w - d)
        let by1 = min(y1, h - d)
        guard bx0 < bx1, by0 < by1 else { return false }
        let offsets = RidgeFilter.offsets(distance: d, stride: qw)
        let newRatio = c.newRatio
        let rimRatio = c.rimRatio
        let minRidge = c.minRidge
        let cleanRatio = c.cleanRatio
        let cleanRidge = c.cleanRidge
        let confirm = c.confirmReadings
        let darken = c.darkenRate
        let brighten = c.brightenRate
        let wait = Int32(c.visitWaitFrames)
        let grace = Int32(c.visitGraceFrames)
        let rawOffsets = RidgeFilter.offsets(distance: d, stride: sw)
        let penX = context.pen?.x ?? -1e9
        let penY = context.pen?.y ?? -1e9
        let confirm2 = context.confirmRadius * context.confirmRadius
        let ringSize = Self.strokeRingSize
        let ring = strokeRing
        let ringFrame = strokeRingFrame
        var changed = false
        ratio.withUnsafeBufferPointer { q in
            current.withUnsafeBufferPointer { cur in
                pixels.withUnsafeMutableBufferPointer { px in
                    inkAlpha.withUnsafeMutableBufferPointer { ink in
                        for y in by0..<by1 {
                            for x in bx0..<bx1 {
                                let g = y * w + x
                                guard ink[g] == 0 else { continue }
                                let qi = (y - qy0) * qw + (x - qx0)
                                let qc = q[qi]
                                guard qc >= 0 else { continue }
                                let ridge = RidgeFilter.contrast(q, qi, offsets)
                                guard ridge >= 0 else { continue }
                                let ci = (y - oy) * sw + x - ox
                                let v = cur[ci]
                                // The blurred rim of captured ink (darker, but not a line of its own) grows it by a
                                // pixel.
                                var rim = false
                                if qc <= rimRatio, ridge < minRidge || qc > newRatio {
                                    for (ex, ey) in Self.neighbors {
                                        let n = g + ey * w + ex
                                        if ink[n] > 0, !px[n].rim {
                                            rim = true
                                            break
                                        }
                                    }
                                }
                                if rim || (ridge >= minRidge && qc <= newRatio) {
                                    let level = UInt8(min(max(qc * 255, 0), 255))
                                    if px[g].run == 0 { px[g].firstDark = now }
                                    px[g].darkest = min(px[g].darkest, level)
                                    // Only readings away from the pen confirm: near it, the nib, its cone and the
                                    // apex of its shadow are thin dark lines too.
                                    let dx = Double(x) + 0.5 - penX
                                    let dy = Double(y) + 0.5 - penY
                                    guard dx * dx + dy * dy >= confirm2 else { continue }
                                    px[g].run = px[g].run < 255 ? px[g].run + 1 : 255
                                    guard Int(px[g].run) >= confirm else { continue }
                                    let clean = px[g].clean
                                    let visit = px[g].visit
                                    let known = clean != Self.unknown
                                    // A pale pen body or the pen's shadow over fresh ink can fake a clean reading
                                    // just after it was laid, so visits shortly before the last clean reading count.
                                    // Not visited (yet): the tip track may come by late, so wait a while.
                                    let visited = visit >= clean - grace
                                    if known, !visited, now - px[g].firstDark <= wait { continue }
                                    if known, visited {
                                        ink[g] = Self.opacity(px[g].darkest)
                                        px[g].rim = rim
                                        px[g].structure = UInt8(min(max(v, 1), 255))
                                        changed = true
                                        let slot = Int(visit) % ringSize
                                        if ringFrame[slot] == visit, ring[slot] >= 0 {
                                            credits[Int(ring[slot]), default: 0] += 1
                                        }
                                    } else {
                                        // An old dark line: never seen clean, or the pen never came.
                                        px[g].reference = v
                                        px[g].run = 0
                                        px[g].darkest = 255
                                        if px[g].structure == 0 { px[g].structure = UInt8(min(max(v, 1), 255)) }
                                    }
                                    continue
                                }
                                // Clean = blank paper (or a faint rule): no line in the ratio image *and* none in
                                // the frame itself, so old ink first seen late (a blurred or half-hidden first look
                                // made it the reference) never counts as clean.
                                let isClean =
                                    qc >= cleanRatio && ridge < cleanRidge
                                    && RidgeFilter.contrast(cur, ci, rawOffsets) < cleanRidge
                                if isClean {
                                    px[g].clean = now
                                    if px[g].structure == 0 { px[g].structure = UInt8(min(max(v, 1), 255)) }
                                    px[g].run = 0
                                    px[g].darkest = 255
                                }
                                let old = px[g].reference
                                if v > old {
                                    px[g].reference = old + (v - old) * brighten
                                } else if isClean {
                                    px[g].reference = old + (v - old) * darken
                                }
                            }
                        }
                    }
                }
            }
        }
        return changed
    }

    /// Samples the frame's luma into `current` (`width × height`, row-major) at desk-raster pixels starting at
    /// (`originX`, `originY`); -1 where covered or off-frame. `nearOccluder` flags samples close to a hand or the pen.
    private mutating func sampleRegion(
        originX: Double, originY: Double, width sw: Int, height sh: Int, context: TileContext
    ) {
        let w = Double(configuration.rasterWidth)
        let h = Double(configuration.rasterHeight)
        let imageSize = context.frame.image.size
        let mapping = context.mapping
        func corner(_ x: Double, _ y: Double) -> Vec2 {
            mapping.imagePoint(fromDesk: Vec2(x / w, y / h)) * imageSize
        }
        let ex = originX + Double(sw)
        let ey = originY + Double(sh)
        let c00 = corner(originX, originY)
        let c10 = corner(ex, originY)
        let c01 = corner(originX, ey)
        let c11 = corner(ex, ey)
        let lo = Vec2(min(min(c00.x, c10.x), min(c01.x, c11.x)), min(min(c00.y, c10.y), min(c01.y, c11.y)))
        let hi = Vec2(max(max(c00.x, c10.x), max(c01.x, c11.x)), max(max(c00.y, c10.y), max(c01.y, c11.y)))
        let occ = context.occluders.near(lo, hi)
        let nearOcc = context.nearOccluders.near(lo, hi)
        let open = occ.isEmpty
        let far = nearOcc.isEmpty
        let luma = context.frame.luma
        let iw = luma.width
        let ih = luma.height
        let maxX = Double(iw - 1)
        let maxY = Double(ih - 1)
        luma.pixels.withUnsafeBufferPointer { px in
            current.withUnsafeMutableBufferPointer { cur in
                nearOccluder.withUnsafeMutableBufferPointer { flag in
                    for j in 0..<sh {
                        let fy = (Double(j) + 0.5) / Double(sh)
                        let left = Vec2.lerp(c00, c01, fy)
                        let right = Vec2.lerp(c10, c11, fy)
                        for i in 0..<sw {
                            let fx = (Double(i) + 0.5) / Double(sw)
                            let p = Vec2.lerp(left, right, fx)
                            let k = j * sw + i
                            flag[k] = !far && nearOcc.covers(p)
                            let ix = p.x - 0.5
                            let iy = p.y - 0.5
                            guard ix >= 0, iy >= 0, ix <= maxX, iy <= maxY, open || !occ.covers(p) else {
                                cur[k] = -1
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
                            cur[k] = top + (bottom - top) * ty
                        }
                    }
                }
            }
        }
    }

    /// Adds tile [x0, x1) × [y0, y1)'s page-drift evidence to this frame's (Lucas–Kanade on log luma, so shadows and
    /// exposure, which scale luma, cancel): per sample, the page structure's gradient g and the residual r = log(frame)
    /// − log(structure) − the tile's mean residual (clamped, so fresh ink or a passing edge cannot dominate) give
    /// g gᵀ and g r. Samples need a known structure (and its 4-neighborhood), a frame reading away from hands and the
    /// pen, and to lie outside the fresh-ink area around the pen. `current` holds the frame sampled at the current
    /// drift, origin (`originX`, `originY`).
    private mutating func accumulateAlignment(
        x0: Int, y0: Int, x1: Int, y1: Int, originX ox: Int, originY oy: Int, stride sw: Int, height sh: Int,
        context: TileContext
    ) {
        let c = configuration
        guard c.driftGain > 0 else { return }
        let w = c.rasterWidth
        let h = c.rasterHeight
        // The page structure (log luma) over the tile grown by one pixel.
        let ax0 = x0 - 1
        let ay0 = y0 - 1
        let aw = x1 - x0 + 2
        let ah = y1 - y0 + 2
        pixels.withUnsafeBufferPointer { px in
            appearance.withUnsafeMutableBufferPointer { out in
                for j in 0..<ah {
                    let y = ay0 + j
                    for i in 0..<aw {
                        let x = ax0 + i
                        guard x >= 0, y >= 0, x < w, y < h else {
                            out[j * aw + i] = -1
                            continue
                        }
                        let e = px[y * w + x].structure
                        out[j * aw + i] = e == 0 ? -1 : Self.logTable[Int(e)]
                    }
                }
            }
        }
        let penX = context.pen?.x ?? -1e9
        let penY = context.pen?.y ?? -1e9
        let fresh2 = context.confirmRadius * context.confirmRadius
        let minGradient = c.minAlignGradient
        alignGradientX.removeAll(keepingCapacity: true)
        alignGradientY.removeAll(keepingCapacity: true)
        alignResidual.removeAll(keepingCapacity: true)
        appearance.withUnsafeBufferPointer { app in
            current.withUnsafeBufferPointer { cur in
                nearOccluder.withUnsafeBufferPointer { near in
                    for y in y0..<y1 {
                        for x in x0..<x1 {
                            let ex = Double(x) + 0.5 - penX
                            let ey = Double(y) + 0.5 - penY
                            guard ex * ex + ey * ey > fresh2 else { continue }
                            let a = (y - ay0) * aw + x - ax0
                            let e = app[a]
                            let l = app[a - 1]
                            let r = app[a + 1]
                            let u = app[a - aw]
                            let dn = app[a + aw]
                            guard e >= 0, l >= 0, r >= 0, u >= 0, dn >= 0 else { continue }
                            let gx = (r - l) / 2
                            let gy = (dn - u) / 2
                            guard gx * gx + gy * gy >= minGradient * minGradient else { continue }
                            let k = (y - oy) * sw + x - ox
                            let v = cur[k]
                            guard v > 0, !near[k] else { continue }
                            alignResidual.append(Self.logTable[min(Int(v + 0.5), 255)] - e)
                            alignGradientX.append(gx)
                            alignGradientY.append(gy)
                        }
                    }
                }
            }
        }
        let n = alignResidual.count
        guard n >= max(c.minAlignPoints, 1) else { return }
        var mean: Float = 0
        for r in alignResidual { mean += r }
        mean /= Float(n)
        let clampTo = Self.alignResidualClamp
        var sums = (xx: Float(0), xy: Float(0), yy: Float(0), xr: Float(0), yr: Float(0))
        for k in 0..<n {
            let r = min(max(alignResidual[k] - mean, -clampTo), clampTo)
            let gx = alignGradientX[k]
            let gy = alignGradientY[k]
            sums.xx += gx * gx
            sums.xy += gx * gy
            sums.yy += gy * gy
            sums.xr += gx * r
            sums.yr += gy * r
        }
        alignSums.xx += Double(sums.xx)
        alignSums.xy += Double(sums.xy)
        alignSums.yy += Double(sums.yy)
        alignSums.xr += Double(sums.xr)
        alignSums.yr += Double(sums.yr)
        alignSamples += n
    }

    /// Log luma per 8-bit level (floored at 4).
    static let logTable: [Float] = (0...255).map { log(Float(max($0, 4))) }

    /// Largest |log residual| one alignment sample contributes.
    static let alignResidualClamp: Float = 0.2
}
