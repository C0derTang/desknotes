import DeskNotesCore
import Foundation

/// Deterministic software renderer for synthetic Desk View frames.
///
/// Layer order: desk → ink → shadows (pen + hands, multiplied onto the desk) → hands (and `extraSkin`) → pen
/// (optionally motion-blurred) → index finger again when `penUnderIndexFinger` → optical Gaussian blur → ambient +
/// sensor noise. All geometry is in pixel space with pixel centers at integer + 0.5. Identical specs give
/// bit-identical output.
///
/// Speed (tests render thousands of frames in unoptimized debug builds): desks that recur are cached (`DeskCache`),
/// together with their blurred versions, so the blur only recomputes pixels near what was drawn over the desk; the
/// result is bit-identical to blurring the whole frame (`SceneRendererGoldenTests`).
public enum SceneRenderer {
    /// Renders `spec` and returns the image with its ground truth.
    public static func render(_ spec: SceneSpec) -> RenderedScene {
        let width = max(1, spec.size.width)
        let height = max(1, spec.size.height)
        let imageSize = Vec2(Double(width), Double(height))
        let canvas = FloatCanvas(width: width, height: height)
        let desk = DeskCache.shared.paint(spec.desk, offset: spec.deskOffset, into: canvas)

        // Ink lies on the desk surface, so shadows and hands cover it.
        let mask = CoverageLayer(width: width, height: height, withShade: false)
        var inkPaths = spec.inkStrokes
        if !spec.inkPolyline.isEmpty { inkPaths.insert(spec.inkPolyline, at: 0) }
        for path in inkPaths where !path.isEmpty {
            let pts = path.map { $0 * imageSize + spec.deskOffset }
            if pts.count == 1 {
                mask.addCapsule(pts[0], pts[0], ra: inkRadius, rb: inkRadius, softA: 0.5, softB: 0.5)
            }
            for i in 1..<max(pts.count, 1) {
                mask.addCapsule(pts[i - 1], pts[i], ra: inkRadius, rb: inkRadius, softA: 0.5, softB: 0.5)
            }
        }
        mask.blend(into: canvas, color: inkColor, alpha: spec.inkOpacity)
        mask.clear()

        // Shadows.
        let light = spec.light
        let shadowDir = light.direction.normalized
        let k = light.shadowPixelsPerMM
        var trueTipShadow: Vec2?
        if let pen = spec.pen {
            // Lay the shadow out exactly like the pen body (apex cap centered `apexRadius` behind the tip), with
            // each point displaced by its own height, so the shadow extremity is exactly `trueTipShadow`.
            let geo = PenGeometry(pen, imageSize: imageSize)
            let tipHeight = max(pen.height, 0)
            func height(at s: Double) -> Double { tipHeight + pen.gripHeightAboveTip * s / geo.length }
            func shadow(at s: Double) -> Vec2 { geo.tip + geo.axis * s + shadowDir * (height(at: s) * k) }
            let stations = [geo.apexRadius, geo.coneLength, geo.length, geo.length + geo.tail]
            let radii = [geo.apexRadius, geo.radius, geo.radius, geo.radius]
            for i in 1..<stations.count where stations[i] > stations[i - 1] {
                mask.addCapsule(
                    shadow(at: stations[i - 1]), shadow(at: stations[i]), ra: radii[i - 1], rb: radii[i],
                    softA: penumbra(height(at: stations[i - 1]) * k, light),
                    softB: penumbra(height(at: stations[i]) * k, light))
            }
            trueTipShadow = (geo.tip + shadowDir * (tipHeight * k)) / imageSize
        }
        let handLandmarks = spec.hands.map {
            SyntheticHand.pixelLandmarks(
                pose: $0.pose, anchor: $0.anchor, rotation: $0.rotation, scale: $0.scale, imageSize: imageSize)
        }
        for (placement, landmarks) in zip(spec.hands, handLandmarks) {
            var handHeight = spec.handHeightMM
            if case .penGrip = placement.pose { handHeight += max(spec.pen?.height ?? 0, 0) }
            let offset = shadowDir * (max(handHeight, 0) * k)
            let soft = penumbra(max(handHeight, 0) * k, light) + 0.5
            let shapes = HandShapes(landmarks: landmarks, scale: placement.scale)
            for c in shapes.capsules {
                mask.addCapsule(c.a + offset, c.b + offset, ra: c.ra, rb: c.rb, softA: soft, softB: soft)
            }
            mask.addConvexPolygon(shapes.palm.map { $0 + offset }, soft: soft)
        }
        if !spec.extraSkin.isEmpty {
            let offset = shadowDir * (max(spec.handHeightMM, 0) * k)
            let soft = penumbra(max(spec.handHeightMM, 0) * k, light) + 0.5
            for c in spec.extraSkin {
                mask.addCapsule(c.a + offset, c.b + offset, ra: c.radius, rb: c.radius, softA: soft, softB: soft)
            }
        }
        mask.darken(canvas, strength: Float(min(max(light.shadowStrength, 0), 1)))

        // Hands.
        let skin = CoverageLayer(width: width, height: height, withShade: true)
        for (placement, landmarks) in zip(spec.hands, handLandmarks) {
            let shapes = HandShapes(landmarks: landmarks, scale: placement.scale)
            for c in shapes.capsules {
                skin.addCapsule(c.a, c.b, ra: c.ra, rb: c.rb, softA: 0.5, softB: 0.5, shade: c.shade)
            }
            skin.addConvexPolygon(shapes.palm, soft: 0.5, shade: HandShapes.palmShade, axis: shapes.palmAxis)
        }
        for c in spec.extraSkin {
            skin.addCapsule(c.a, c.b, ra: c.radius, rb: c.radius, softA: 0.5, softB: 0.5, shade: 1)
        }
        let handColor = spec.skinColor.map { (Float($0.r), Float($0.g), Float($0.b)) } ?? skinColor
        skin.blend(into: canvas, color: handColor, alpha: 1)

        // Pen on top of everything, smeared over `penMotion` when the pen moved during the exposure.
        if let pen = spec.pen {
            PenPainter.paint(pen, motion: spec.penMotion, imageSize: imageSize, into: canvas)
            // Real writing grips: the index fingertip lies over the pen.
            if spec.penUnderIndexFinger {
                let over = CoverageLayer(width: width, height: height, withShade: true)
                for (placement, landmarks) in zip(spec.hands, handLandmarks) {
                    guard case .penGrip = placement.pose else { continue }
                    let shapes = HandShapes(landmarks: landmarks, scale: placement.scale)
                    for c in shapes.capsules where c.finger == .index {
                        over.addCapsule(c.a, c.b, ra: c.ra, rb: c.rb, softA: 0.5, softB: 0.5, shade: c.shade)
                    }
                }
                over.blend(into: canvas, color: handColor, alpha: 1)
            }
        }

        // Optics: soft focus before sensor noise.
        if spec.blurSigma > 0 {
            let blurredDesk = desk.flatMap { DeskCache.shared.blurred($0, sigma: spec.blurSigma) }
            withExtendedLifetime(blurredDesk) {
                canvas.gaussianBlur(sigma: spec.blurSigma, blurredDesk: blurredDesk?.pointer)
            }
        }

        let (image, luma) = canvas.quantize(ambient: light.ambient, noiseSigma: spec.noiseSigma, seed: spec.seed)
        return RenderedScene(
            image: image, luma: luma,
            hands: spec.hands.map { SyntheticHand.observation($0, imageSize: imageSize) },
            trueTip: spec.pen?.tip,
            trueTipShadow: trueTipShadow,
            penTouching: spec.pen.map { $0.height <= 0 } ?? false)
    }

    static let inkRadius = 1.5
    static let inkColor: (Float, Float, Float) = (30, 30, 38)
    static let skinColor: (Float, Float, Float) = (168, 120, 96)

    /// Edge half-width of a shadow whose caster is `offsetPixels` above the desk (penumbra grows with height).
    static func penumbra(_ offsetPixels: Double, _ light: LightSpec) -> Double {
        0.5 + light.penumbraPerPixel * offsetPixels
    }
}

// MARK: - Buffers

/// RGB float working image (channel values in 0...255 before ambient).
///
/// Bulk fills and copies use `memset`/`memcpy`: the generic `initialize(repeating:)`/`update(from:)` run element by
/// element in unoptimized builds.
final class FloatCanvas {
    let width: Int
    let height: Int
    let rgb: UnsafeMutablePointer<Float>
    /// Per row, the inclusive x range that may differ from the painted desk (`dirtyLo > dirtyHi` = untouched).
    let dirtyLo: UnsafeMutablePointer<Int>
    let dirtyHi: UnsafeMutablePointer<Int>

    init(width: Int, height: Int) {
        self.width = width
        self.height = height
        rgb = .allocate(capacity: width * height * 3)
        memset(rgb, 0, width * height * 3 * MemoryLayout<Float>.stride)
        dirtyLo = .allocate(capacity: height)
        dirtyHi = .allocate(capacity: height)
        var y = 0
        while y < height {
            dirtyLo[y] = Int.max
            dirtyHi[y] = -1
            y += 1
        }
    }

    deinit {
        rgb.deallocate()
        dirtyLo.deallocate()
        dirtyHi.deallocate()
    }

    /// Marks columns `x0...x1` of row `y` as drawn over (clamped to the image).
    func markDirty(row y: Int, _ x0: Int, _ x1: Int) {
        guard y >= 0, y < height else { return }
        let a = max(x0, 0)
        let b = min(x1, width - 1)
        guard a <= b else { return }
        if a < dirtyLo[y] { dirtyLo[y] = a }
        if b > dirtyHi[y] { dirtyHi[y] = b }
    }

    /// Marks every row clean (the canvas now equals the desk it is compared with).
    func clearDirty() {
        var y = 0
        while y < height {
            dirtyLo[y] = Int.max
            dirtyHi[y] = -1
            y += 1
        }
    }

    /// Marks the inclusive pixel rectangle as drawn over (clamped to the image).
    func markDirty(_ x0: Int, _ y0: Int, _ x1: Int, _ y1: Int) {
        var y = max(y0, 0)
        let last = min(y1, height - 1)
        while y <= last {
            markDirty(row: y, x0, x1)
            y += 1
        }
    }

    /// Separable Gaussian blur (kernel truncated at ±2σ, renormalized, edges clamped). With `blurredDesk` (the same
    /// blur of the bare desk this canvas was painted on), only pixels within the kernel reach of drawn-over pixels are
    /// computed; every other pixel's kernel window sees bare desk only, so its value is copied — bit-identical.
    func gaussianBlur(sigma: Double, blurredDesk: UnsafePointer<Float>? = nil) {
        let radius = min(8, max(1, Int((2 * sigma).rounded(.up))))
        let taps = 2 * radius + 1
        let weights = UnsafeMutablePointer<Float>.allocate(capacity: taps)
        let tmp = UnsafeMutablePointer<Float>.allocate(capacity: width * height * 3)
        defer {
            weights.deallocate()
            tmp.deallocate()
        }
        var total = 0.0
        var t = 0
        while t < taps {
            let d = Double(t - radius)
            let wt = exp(-d * d / (2 * sigma * sigma))
            weights[t] = Float(wt)
            total += wt
            t += 1
        }
        t = 0
        while t < taps {
            weights[t] /= Float(total)
            t += 1
        }
        if let blurredDesk {
            partialBlur(blurredDesk: blurredDesk, tmp: tmp, weights: weights, radius: radius)
            return
        }
        Self.blurPass(
            from: rgb, to: tmp, count: width, lines: height, step: 3, lineStride: width * 3,
            weights: weights, radius: radius)
        Self.blurPass(
            from: tmp, to: rgb, count: height, lines: width, step: width * 3, lineStride: 3,
            weights: weights, radius: radius)
    }

    /// `gaussianBlur` over the rows and columns within the kernel reach of the dirty spans; the rest is `blurredDesk`.
    /// Horizontal pass into `tmp` on rows `y'` over the hull of the output spans of rows `y' ± radius` (everything the
    /// vertical pass reads), then the vertical pass on the output spans, row by row, with the per-pixel arithmetic of
    /// `blurPass`.
    private func partialBlur(
        blurredDesk: UnsafePointer<Float>, tmp: UnsafeMutablePointer<Float>, weights: UnsafeMutablePointer<Float>,
        radius: Int
    ) {
        let w = width
        let h = height
        // Output spans: pixels whose (2r+1)² window touches a dirty pixel.
        let outLo = UnsafeMutablePointer<Int>.allocate(capacity: h)
        let outHi = UnsafeMutablePointer<Int>.allocate(capacity: h)
        let tmpLo = UnsafeMutablePointer<Int>.allocate(capacity: h)
        let tmpHi = UnsafeMutablePointer<Int>.allocate(capacity: h)
        defer {
            outLo.deallocate()
            outHi.deallocate()
            tmpLo.deallocate()
            tmpHi.deallocate()
        }
        Self.dilateRows(lo: dirtyLo, hi: dirtyHi, into: outLo, outHi, rows: h, radius: radius, pad: radius, width: w)
        Self.dilateRows(lo: outLo, hi: outHi, into: tmpLo, tmpHi, rows: h, radius: radius, pad: 0, width: w)
        var y = 0
        while y < h {
            if tmpLo[y] <= tmpHi[y] {
                Self.blurRange(
                    from: rgb + y * w * 3, to: tmp + y * w * 3, count: w, step: 3, first: tmpLo[y], last: tmpHi[y],
                    weights: weights, radius: radius)
            }
            y += 1
        }
        memcpy(rgb, blurredDesk, w * h * 3 * MemoryLayout<Float>.stride)
        let step = w * 3
        let s2 = 2 * step
        let fast = radius == 2
        let w0 = weights[0]
        let w1 = weights[1]
        let w2 = weights[2]
        let lastRow = h - 1
        y = 0
        while y < h {
            let x0 = outLo[y]
            let x1 = outHi[y]
            if x0 > x1 {
                y += 1
                continue
            }
            let interior = fast && y >= 2 && y <= lastRow - 2
            let unrolled = (radius == 3 || radius == 4) && y >= radius && y <= lastRow - radius
            var x = x0
            while x <= x1 {
                let o = rgb + (y * w + x) * 3
                if unrolled {
                    Self.taps(tmp + (y * w + x) * 3, step: step, radius: radius, weights: weights, into: o)
                } else if interior {
                    let c = tmp + (y * w + x) * 3
                    let m1 = c - step
                    let m2 = c - s2
                    let p1 = c + step
                    let p2 = c + s2
                    o[0] = c[0] * w2 + (m1[0] + p1[0]) * w1 + (m2[0] + p2[0]) * w0
                    o[1] = c[1] * w2 + (m1[1] + p1[1]) * w1 + (m2[1] + p2[1]) * w0
                    o[2] = c[2] * w2 + (m1[2] + p1[2]) * w1 + (m2[2] + p2[2]) * w0
                } else {
                    let s = tmp + x * 3
                    var r: Float = 0
                    var g: Float = 0
                    var b: Float = 0
                    var k = -radius
                    while k <= radius {
                        var j = y + k
                        j = j < 0 ? 0 : (j > lastRow ? lastRow : j)
                        let i = j * step
                        let wt = weights[k + radius]
                        r += s[i] * wt
                        g += s[i + 1] * wt
                        b += s[i + 2] * wt
                        k += 1
                    }
                    o[0] = r
                    o[1] = g
                    o[2] = b
                }
                x += 1
            }
            y += 1
        }
    }

    /// The tap loop of `blurRange` for one pixel at `c` away from the edges, unrolled for radius 3 and 4 (σ 1.25–2,
    /// the real-like scenes' blur): the same products summed in the same order, about 3× faster unoptimized.
    private static func taps(
        _ c: UnsafeMutablePointer<Float>, step: Int, radius: Int, weights: UnsafeMutablePointer<Float>,
        into o: UnsafeMutablePointer<Float>
    ) {
        let w0 = weights[0]
        let w1 = weights[1]
        let w2 = weights[2]
        let w3 = weights[3]
        let w4 = weights[4]
        let w5 = weights[5]
        let w6 = weights[6]
        var r: Float = 0
        var g: Float = 0
        var b: Float = 0
        if radius == 3 {
            let a = c - 3 * step
            let e = c - 2 * step
            let f = c - step
            let h = c + step
            let k = c + 2 * step
            let l = c + 3 * step
            r += a[0] * w0
            r += e[0] * w1
            r += f[0] * w2
            r += c[0] * w3
            r += h[0] * w4
            r += k[0] * w5
            r += l[0] * w6
            g += a[1] * w0
            g += e[1] * w1
            g += f[1] * w2
            g += c[1] * w3
            g += h[1] * w4
            g += k[1] * w5
            g += l[1] * w6
            b += a[2] * w0
            b += e[2] * w1
            b += f[2] * w2
            b += c[2] * w3
            b += h[2] * w4
            b += k[2] * w5
            b += l[2] * w6
        } else {
            let w7 = weights[7]
            let w8 = weights[8]
            let a = c - 4 * step
            let e = c - 3 * step
            let f = c - 2 * step
            let h = c - step
            let k = c + step
            let l = c + 2 * step
            let m = c + 3 * step
            let n = c + 4 * step
            r += a[0] * w0
            r += e[0] * w1
            r += f[0] * w2
            r += h[0] * w3
            r += c[0] * w4
            r += k[0] * w5
            r += l[0] * w6
            r += m[0] * w7
            r += n[0] * w8
            g += a[1] * w0
            g += e[1] * w1
            g += f[1] * w2
            g += h[1] * w3
            g += c[1] * w4
            g += k[1] * w5
            g += l[1] * w6
            g += m[1] * w7
            g += n[1] * w8
            b += a[2] * w0
            b += e[2] * w1
            b += f[2] * w2
            b += h[2] * w3
            b += c[2] * w4
            b += k[2] * w5
            b += l[2] * w6
            b += m[2] * w7
            b += n[2] * w8
        }
        o[0] = r
        o[1] = g
        o[2] = b
    }

    /// For each row, the hull of the spans of rows within `radius`, widened by `pad` and clamped to the width.
    private static func dilateRows(
        lo: UnsafeMutablePointer<Int>, hi: UnsafeMutablePointer<Int>, into outLo: UnsafeMutablePointer<Int>,
        _ outHi: UnsafeMutablePointer<Int>, rows: Int, radius: Int, pad: Int, width: Int
    ) {
        var y = 0
        while y < rows {
            var a = Int.max
            var b = -1
            var k = max(0, y - radius)
            let end = min(rows - 1, y + radius)
            while k <= end {
                if lo[k] <= hi[k] {
                    if lo[k] < a { a = lo[k] }
                    if hi[k] > b { b = hi[k] }
                }
                k += 1
            }
            if a <= b {
                outLo[y] = max(0, a - pad)
                outHi[y] = min(width - 1, b + pad)
            } else {
                outLo[y] = Int.max
                outHi[y] = -1
            }
            y += 1
        }
    }

    /// 1D convolution of interleaved RGB along `lines` lines of `count` pixels (`step` floats apart).
    private static func blurPass(
        from src: UnsafeMutablePointer<Float>, to dst: UnsafeMutablePointer<Float>, count: Int, lines: Int,
        step: Int, lineStride: Int, weights: UnsafeMutablePointer<Float>, radius: Int
    ) {
        var line = 0
        while line < lines {
            blurRange(
                from: src + line * lineStride, to: dst + line * lineStride, count: count, step: step, first: 0,
                last: count - 1, weights: weights, radius: radius)
            line += 1
        }
    }

    /// Pixels `first...last` of one line of `blurPass`.
    private static func blurRange(
        from s: UnsafeMutablePointer<Float>, to d: UnsafeMutablePointer<Float>, count: Int, step: Int, first: Int,
        last lastIndex: Int, weights: UnsafeMutablePointer<Float>, radius: Int
    ) {
        let last = count - 1
        // Unrolled 5-tap interior path for the common sigma ≈ 1 kernel (the -Onone tap loop is the hot spot).
        let fast = radius == 2
        let w0 = weights[0]
        let w1 = weights[1]
        let w2 = weights[2]
        let s2 = 2 * step
        let unrolled = radius == 3 || radius == 4
        var i = first
        while i <= lastIndex {
            if unrolled && i >= radius && i <= last - radius {
                taps(s + i * step, step: step, radius: radius, weights: weights, into: d + i * step)
                i += 1
                continue
            }
            if fast && i >= 2 && i <= last - 2 {
                let c = s + i * step
                let m1 = c - step
                let m2 = c - s2
                let p1 = c + step
                let p2 = c + s2
                let o = d + i * step
                o[0] = c[0] * w2 + (m1[0] + p1[0]) * w1 + (m2[0] + p2[0]) * w0
                o[1] = c[1] * w2 + (m1[1] + p1[1]) * w1 + (m2[1] + p2[1]) * w0
                o[2] = c[2] * w2 + (m1[2] + p1[2]) * w1 + (m2[2] + p2[2]) * w0
                i += 1
                continue
            }
            var r: Float = 0
            var g: Float = 0
            var b: Float = 0
            var k = -radius
            while k <= radius {
                var j = i + k
                j = j < 0 ? 0 : (j > last ? last : j)
                let o = j * step
                let wt = weights[k + radius]
                r += s[o] * wt
                g += s[o + 1] * wt
                b += s[o + 2] * wt
                k += 1
            }
            let o = i * step
            d[o] = r
            d[o + 1] = g
            d[o + 2] = b
            i += 1
        }
    }

    /// Applies ambient light and seeded gaussian sensor noise, then converts to BGRA bytes and (in the same pass, as
    /// `BGRAImage.luma()` computes it) Rec. 601 luma. Pointer-walking loop with masking shifts: the unoptimized
    /// per-index arithmetic and checked shifts used to dominate debug test runs.
    func quantize(ambient: Double, noiseSigma: Double, seed: UInt64) -> (BGRAImage, LumaImage) {
        let count = width * height
        let gauss = UnsafeMutablePointer<Float>.allocate(capacity: 4096)
        defer { gauss.deallocate() }
        var rng = SeededRandom(seed: seed ^ 0x5DEE_CE66_D1CE_F00D)
        for i in 0..<4096 { gauss[i] = noiseSigma > 0 ? Float(rng.nextGaussian() * noiseSigma) : 0 }
        let amb = Float(max(ambient, 0))
        let noisy = noiseSigma > 0
        let firstState = SeededRandom.mix(seed &+ 0x1234_5678_9ABC_DEF1)
        let table = UnsafePointer(gauss)
        var lumaPixels: [UInt8] = []
        let pixels = [UInt8](unsafeUninitializedCapacity: count * 4) { bgra, written in
            lumaPixels = [UInt8](unsafeUninitializedCapacity: count) { lumaBuffer, lumaWritten in
                var state = firstState
                var s = UnsafePointer(rgb)
                let end = s + count * 3
                var o = bgra.baseAddress!
                var l = lumaBuffer.baseAddress!
                while s < end {
                    var r = s[0] * amb
                    var g = s[1] * amb
                    var b = s[2] * amb
                    if noisy {
                        state &+= 0x9E37_79B9_7F4A_7C15
                        var z = state
                        z = (z ^ (z &>> 30)) &* 0xBF58_476D_1CE4_E5B9
                        z = (z ^ (z &>> 27)) &* 0x94D0_49BB_1331_11EB
                        z ^= z &>> 31
                        r += table[Int(truncatingIfNeeded: z & 4095)]
                        g += table[Int(truncatingIfNeeded: (z &>> 16) & 4095)]
                        b += table[Int(truncatingIfNeeded: (z &>> 32) & 4095)]
                    }
                    r += 0.5
                    g += 0.5
                    b += 0.5
                    r = r < 0 ? 0 : (r > 255 ? 255 : r)
                    g = g < 0 ? 0 : (g > 255 ? 255 : g)
                    b = b < 0 ? 0 : (b > 255 ? 255 : b)
                    let rb = UInt8(r)
                    let gb = UInt8(g)
                    let bb = UInt8(b)
                    o[0] = bb
                    o[1] = gb
                    o[2] = rb
                    o[3] = 255
                    let y = (Int(rb) &* 77 &+ Int(gb) &* 150 &+ Int(bb) &* 29) &>> 8
                    l[0] = UInt8(truncatingIfNeeded: y)
                    s += 3
                    o += 4
                    l += 1
                }
                lumaWritten = count
            }
            written = count * 4
        }
        return (
            BGRAImage(width: width, height: height, pixels: pixels),
            LumaImage(width: width, height: height, pixels: lumaPixels)
        )
    }
}

/// Union-of-shapes coverage mask (max-combined, so overlaps never double-darken), with an optional shade
/// channel and per-row dirty spans so blending only touches the rows and columns that were drawn (and reports them to
/// the canvas as drawn over).
final class CoverageLayer {
    let width: Int
    let height: Int
    let cov: UnsafeMutablePointer<Float>
    let shade: UnsafeMutablePointer<Float>?
    private var minY = Int.max
    private var maxY = -1
    /// Per row, the hull of the drawn shapes' boxes (`rowLo > rowHi` = nothing drawn).
    private let rowLo: UnsafeMutablePointer<Int>
    private let rowHi: UnsafeMutablePointer<Int>

    init(width: Int, height: Int, withShade: Bool) {
        self.width = width
        self.height = height
        cov = .allocate(capacity: width * height)
        memset(cov, 0, width * height * MemoryLayout<Float>.stride)
        if withShade {
            let s = UnsafeMutablePointer<Float>.allocate(capacity: width * height)
            memset(s, 0, width * height * MemoryLayout<Float>.stride)
            shade = s
        } else {
            shade = nil
        }
        rowLo = .allocate(capacity: height)
        rowHi = .allocate(capacity: height)
        var y = 0
        while y < height {
            rowLo[y] = Int.max
            rowHi[y] = -1
            y += 1
        }
    }

    deinit {
        cov.deallocate()
        shade?.deallocate()
        rowLo.deallocate()
        rowHi.deallocate()
    }

    private func clip(_ x0: Double, _ y0: Double, _ x1: Double, _ y1: Double) -> (Int, Int, Int, Int)? {
        guard x1.isFinite, y1.isFinite, x0.isFinite, y0.isFinite else { return nil }
        let ix0 = max(0, Int(max(x0, -1).rounded(.down)))
        let iy0 = max(0, Int(max(y0, -1).rounded(.down)))
        let ix1 = min(width - 1, Int(min(x1, Double(width)).rounded(.up)))
        let iy1 = min(height - 1, Int(min(y1, Double(height)).rounded(.up)))
        guard ix0 <= ix1, iy0 <= iy1 else { return nil }
        minY = min(minY, iy0)
        maxY = max(maxY, iy1)
        var y = iy0
        while y <= iy1 {
            if ix0 < rowLo[y] { rowLo[y] = ix0 }
            if ix1 > rowHi[y] { rowHi[y] = ix1 }
            y += 1
        }
        return (ix0, iy0, ix1, iy1)
    }

    /// Tapered capsule from `a` (radius `ra`, edge half-width `softA`) to `b`. With a shade channel, pixels get
    /// cylindrical shading `shade * (0.80 + 0.20 * sqrt(1 - (d/r)^2))`.
    func addCapsule(
        _ a: Vec2, _ b: Vec2, ra: Double, rb: Double, softA: Double, softB: Double, shade shadeBase: Double = 1
    ) {
        let reach = max(ra, rb) + max(softA, softB) + 1
        guard
            let (x0, y0, x1, y1) = clip(
                min(a.x, b.x) - reach, min(a.y, b.y) - reach, max(a.x, b.x) + reach, max(a.y, b.y) + reach)
        else { return }
        let ax = a.x
        let ay = a.y
        let dx = b.x - a.x
        let dy = b.y - a.y
        let len2 = dx * dx + dy * dy
        let inv = len2 > 1e-12 ? 1 / len2 : 0
        let w = width
        let c = cov
        let s = shade
        // Coverage is 0 wherever the distance to the segment is at least `outer` (r + soft never exceeds it), so each
        // row only visits the columns inside the capsule of radius `outer` (plus a pixel).
        let outer = max(ra, rb) + max(softA, softB)
        let bounded = min(softA, softB) > 0 && outer.isFinite
        var y = y0 - 1
        while y < y1 {
            y += 1
            let py = Double(y) + 0.5 - ay
            var first = x0
            var last = x1
            if bounded {
                guard let (lo, hi) = Self.capsuleRow(py: py, dx: dx, dy: dy, segment: inv > 0, radius: outer) else {
                    continue
                }
                first = max(x0, Int((ax + lo - 0.5).rounded(.down)) - 1)
                last = min(x1, Int((ax + hi - 0.5).rounded(.up)) + 1)
            }
            var x = first - 1
            while x < last {
                x += 1
                let px = Double(x) + 0.5 - ax
                var t = (px * dx + py * dy) * inv
                t = t < 0 ? 0 : (t > 1 ? 1 : t)
                let ex = px - dx * t
                let ey = py - dy * t
                let d = (ex * ex + ey * ey).squareRoot()
                let r = ra + (rb - ra) * t
                let soft = softA + (softB - softA) * t
                var v = (r - d) / (2 * soft) + 0.5
                if v <= 0 { continue }
                if v > 1 { v = 1 }
                let i = y * w + x
                if Float(v) > c[i] { c[i] = Float(v) }
                if let s {
                    let q = r > d ? d / r : 1
                    let sv = Float(shadeBase * (0.80 + 0.20 * (1 - q * q).squareRoot()))
                    if sv > s[i] { s[i] = sv }
                }
            }
        }
    }

    /// The `px` interval (relative to the segment start) of row `py` within `radius` of the segment from the origin to
    /// (`dx`, `dy`) (of the origin alone when not `segment`): the hull of the two end disks and the band between them.
    static func capsuleRow(py: Double, dx: Double, dy: Double, segment: Bool, radius: Double) -> (Double, Double)? {
        var lo = Double.infinity
        var hi = -Double.infinity
        let r2 = radius * radius
        let ha = r2 - py * py
        if ha > 0 {
            let e = ha.squareRoot()
            lo = -e
            hi = e
        }
        guard segment else { return lo <= hi ? (lo, hi) : nil }
        let qy = py - dy
        let hb = r2 - qy * qy
        if hb > 0 {
            let e = hb.squareRoot()
            lo = min(lo, dx - e)
            hi = max(hi, dx + e)
        }
        // Band: |px·dy − py·dx| < radius·len and 0 ≤ px·dx + py·dy ≤ len².
        let len2 = dx * dx + dy * dy
        let reach = radius * len2.squareRoot()
        var bandLo = -Double.infinity
        var bandHi = Double.infinity
        let cross = py * dx
        if abs(dy) > 1e-12 {
            let u = (cross - reach) / dy
            let v = (cross + reach) / dy
            bandLo = min(u, v)
            bandHi = max(u, v)
        } else if abs(cross) >= reach {
            bandLo = .infinity
        }
        let along = py * dy
        if abs(dx) > 1e-12 {
            let u = -along / dx
            let v = (len2 - along) / dx
            bandLo = max(bandLo, min(u, v))
            bandHi = min(bandHi, max(u, v))
        } else if along < 0 || along > len2 {
            bandLo = .infinity
        }
        if bandLo <= bandHi {
            lo = min(lo, bandLo)
            hi = max(hi, bandHi)
        }
        return lo <= hi ? (lo, hi) : nil
    }

    /// Convex polygon (any winding) with an anti-aliased edge of half-width `soft`.
    /// With `axis`, shading is cylindrical around the line through `origin` along `direction`.
    func addConvexPolygon(
        _ points: [Vec2], soft: Double, shade shadeBase: Double = 1,
        axis: (origin: Vec2, direction: Vec2, halfWidth: Double)? = nil
    ) {
        let hull = Self.convexHull(points)
        guard hull.count >= 3 else { return }
        let xs = hull.map(\.x)
        let ys = hull.map(\.y)
        let reach = soft + 1
        guard
            let (x0, y0, x1, y1) = clip(
                xs.min()! - reach, ys.min()! - reach, xs.max()! + reach, ys.max()! + reach)
        else { return }
        // Edge lines n·p + c (n = outward unit normal); hull is counter-clockwise in y-down coordinates.
        var edges: [(nx: Double, ny: Double, c: Double)] = []
        for i in 0..<hull.count {
            let p = hull[i]
            let q = hull[(i + 1) % hull.count]
            let e = (q - p).normalized
            let n = Vec2(e.y, -e.x)
            edges.append((n.x, n.y, -(n.x * p.x + n.y * p.y)))
        }
        let w = width
        let c = cov
        let s = shade
        let axisDir = axis?.direction.normalized ?? .zero
        let axisO = axis?.origin ?? .zero
        let invHalf = axis.map { 1 / max($0.halfWidth, 1e-9) } ?? 0
        edges.withUnsafeBufferPointer { eb in
            let edgeCount = eb.count
            var y = y0 - 1
            while y < y1 {
                y += 1
                let py = Double(y) + 0.5
                // Coverage needs every edge distance below `soft`: n.x·px < soft − n.y·py − c bounds px per edge.
                var lo = -Double.infinity
                var hi = Double.infinity
                if soft > 0 {
                    var k = 0
                    while k < edgeCount {
                        let e = eb[k]
                        k += 1
                        let bound = soft - e.ny * py - e.c
                        if e.nx > 1e-9 {
                            hi = min(hi, bound / e.nx)
                        } else if e.nx < -1e-9 {
                            lo = max(lo, bound / e.nx)
                        } else if bound < -1e-6 {
                            hi = -Double.infinity
                        }
                    }
                }
                guard lo <= hi else { continue }
                let first = lo.isFinite ? max(x0, Int((lo - 0.5).rounded(.down)) - 1) : x0
                let last = hi.isFinite ? min(x1, Int((hi - 0.5).rounded(.up)) + 1) : x1
                var x = first - 1
                while x < last {
                    x += 1
                    let px = Double(x) + 0.5
                    var sd = -Double.infinity
                    var k = 0
                    while k < edgeCount {
                        let e = eb[k]
                        k += 1
                        let d = e.nx * px + e.ny * py + e.c
                        if d > sd { sd = d }
                    }
                    var v = 0.5 - sd / (2 * soft)
                    if v <= 0 { continue }
                    if v > 1 { v = 1 }
                    let i = y * w + x
                    if Float(v) > c[i] { c[i] = Float(v) }
                    if let s {
                        var sv = shadeBase
                        if invHalf > 0 {
                            var q = ((px - axisO.x) * axisDir.y - (py - axisO.y) * axisDir.x) * invHalf
                            q = q < 0 ? -q : q
                            sv *= 0.80 + 0.20 * (q < 1 ? (1 - q * q).squareRoot() : 0)
                        }
                        if Float(sv) > s[i] { s[i] = Float(sv) }
                    }
                }
            }
        }
    }

    /// Andrew's monotone chain; returns the hull with positive signed area in the given coordinates.
    static func convexHull(_ points: [Vec2]) -> [Vec2] {
        let pts = points.sorted { $0.x != $1.x ? $0.x < $1.x : $0.y < $1.y }
        guard pts.count >= 3 else { return pts }
        func turn(_ o: Vec2, _ a: Vec2, _ b: Vec2) -> Double { (a - o).cross(b - o) }
        var lower: [Vec2] = []
        for p in pts {
            while lower.count >= 2 && turn(lower[lower.count - 2], lower[lower.count - 1], p) <= 0 {
                lower.removeLast()
            }
            lower.append(p)
        }
        var upper: [Vec2] = []
        for p in pts.reversed() {
            while upper.count >= 2 && turn(upper[upper.count - 2], upper[upper.count - 1], p) <= 0 {
                upper.removeLast()
            }
            upper.append(p)
        }
        return Array(lower.dropLast() + upper.dropLast())
    }

    /// Alpha-blends `color` (times shade, when present) over the canvas by coverage.
    func blend(into canvas: FloatCanvas, color: (Float, Float, Float), alpha: Float) {
        guard maxY >= minY else { return }
        let rgb = canvas.rgb
        var y = minY - 1
        while y < maxY {
            y += 1
            guard rowLo[y] <= rowHi[y] else { continue }
            canvas.markDirty(row: y, rowLo[y], rowHi[y])
            var x = rowLo[y] - 1
            while x < rowHi[y] {
                x += 1
                let i = y * width + x
                let a = cov[i] * alpha
                if a <= 0 { continue }
                let f = shade?[i] ?? 1
                let j = i * 3
                rgb[j] += (color.0 * f - rgb[j]) * a
                rgb[j + 1] += (color.1 * f - rgb[j + 1]) * a
                rgb[j + 2] += (color.2 * f - rgb[j + 2]) * a
            }
        }
    }

    /// Multiplies the canvas by `1 - strength * coverage`.
    func darken(_ canvas: FloatCanvas, strength: Float) {
        guard maxY >= minY else { return }
        let rgb = canvas.rgb
        var y = minY - 1
        while y < maxY {
            y += 1
            guard rowLo[y] <= rowHi[y] else { continue }
            canvas.markDirty(row: y, rowLo[y], rowHi[y])
            var x = rowLo[y] - 1
            while x < rowHi[y] {
                x += 1
                let i = y * width + x
                let v = cov[i]
                if v <= 0 { continue }
                let f = 1 - strength * v
                let j = i * 3
                rgb[j] *= f
                rgb[j + 1] *= f
                rgb[j + 2] *= f
            }
        }
    }

    /// Resets the drawn region to zero coverage.
    func clear() {
        guard maxY >= minY else { return }
        var y = minY - 1
        while y < maxY {
            y += 1
            guard rowLo[y] <= rowHi[y] else { continue }
            let start = y * width + rowLo[y]
            let bytes = (rowHi[y] - rowLo[y] + 1) * MemoryLayout<Float>.stride
            memset(cov + start, 0, bytes)
            if let shade { memset(shade + start, 0, bytes) }
            rowLo[y] = .max
            rowHi[y] = -1
        }
        minY = .max
        maxY = -1
    }
}

// MARK: - Hand shapes

/// Skin-shape decomposition of a hand: capsules along the 21-landmark bones plus a palm polygon and forearm.
struct HandShapes {
    struct Capsule {
        var a: Vec2
        var b: Vec2
        var ra: Double
        var rb: Double
        var shade: Double
        /// The finger this capsule belongs to (nil = palm, wrist, forearm).
        var finger: Finger? = nil
    }

    static let palmShade = 0.96

    var capsules: [Capsule] = []
    var palm: [Vec2] = []
    var palmAxis: (origin: Vec2, direction: Vec2, halfWidth: Double) = (.zero, Vec2(0, -1), 1)

    init(landmarks lm: [HandJoint: Vec2], scale: Double) {
        func p(_ j: HandJoint) -> Vec2 { lm[j]! }
        func bone(_ a: HandJoint, _ b: HandJoint, _ ra: Double, _ rb: Double, shade: Double = 1, finger: Finger? = nil)
        {
            capsules.append(Capsule(a: p(a), b: p(b), ra: ra * scale, rb: rb * scale, shade: shade, finger: finger))
        }
        let wrist = p(.wrist)
        let forward = (p(.middleMCP) - wrist).normalized
        let side = Vec2(-forward.y, forward.x)  // toward the little finger (+x at rotation 0)
        // Forearm leaves the frame toward the user; wrist and palm edges.
        capsules.append(
            Capsule(
                a: wrist, b: wrist - forward * (1.1 * scale), ra: 0.16 * scale, rb: 0.2 * scale,
                shade: Self.palmShade))
        bone(.indexMCP, .littleMCP, 0.05, 0.045, shade: 0.97)
        // Thumb (thenar eminence is thick).
        bone(.thumbCMC, .thumbMP, 0.06, 0.05)
        bone(.thumbMP, .thumbIP, 0.05, 0.045)
        bone(.thumbIP, .thumbTip, 0.045, 0.037)
        let radii: [(Finger, Double)] = [(.index, 0.047), (.middle, 0.049), (.ring, 0.045), (.little, 0.038)]
        for (finger, r) in radii {
            let j = finger.joints
            bone(j[0], j[1], r, r * 0.93, finger: finger)
            bone(j[1], j[2], r * 0.93, r * 0.85, finger: finger)
            bone(j[2], j[3], r * 0.85, r * 0.72, finger: finger)
        }
        palm = [
            wrist - side * (0.14 * scale), wrist + side * (0.15 * scale), p(.thumbCMC), p(.indexMCP),
            p(.middleMCP), p(.ringMCP), p(.littleMCP),
        ]
        palmAxis = (wrist + side * (0.005 * scale), forward, 0.16 * scale)
    }
}

// MARK: - Pen

/// Pixel-space pen geometry shared by the pen and its shadow.
struct PenGeometry {
    let tip: Vec2
    let axis: Vec2
    let grip: Vec2
    /// Far end of the visible pen body (grip + tail).
    let end: Vec2
    let tail: Double
    let length: Double
    let radius: Double
    let apexRadius: Double
    let coneLength: Double

    init(_ pen: PenSpec, imageSize: Vec2) {
        tip = pen.tipPixel(imageSize: imageSize)
        axis = pen.axis
        length = max(pen.length, 1)
        grip = tip + axis * length
        tail = max(pen.tailLength, 0)
        end = grip + axis * tail
        radius = max(pen.bodyWidth / 2, 0.5)
        apexRadius = min(1.2, radius)
        coneLength = min(max(pen.nibLength ?? 0.08 * length, 2 * apexRadius + 1), length)
    }
}

enum PenPainter {
    static let nibColor: (Float, Float, Float) = (34, 34, 39)

    /// Paints `pen`; when `motion` (pixel displacement of the pen during the exposure, ending at the current
    /// position) is non-zero, averages sub-frame renders along it so the pen is smeared like a real exposure.
    static func paint(_ pen: PenSpec, motion: Vec2, imageSize: Vec2, into canvas: FloatCanvas) {
        let g = PenGeometry(pen, imageSize: imageSize)
        let travel = motion.length
        guard travel >= 0.25, travel.isFinite else {
            paint(g, pen: pen, into: canvas)
            return
        }
        // Sub-frames at most ~1 px apart; a pure translation, so the union of the end bboxes covers all of them.
        let steps = min(16, max(3, Int(travel.rounded(.up)) + 1))
        let reach = g.radius + 2
        let start = (tip: g.tip - motion, end: g.end - motion)
        let x0 = max(0, Int((min(g.tip.x, g.end.x, start.tip.x, start.end.x) - reach).rounded(.down)))
        let y0 = max(0, Int((min(g.tip.y, g.end.y, start.tip.y, start.end.y) - reach).rounded(.down)))
        let x1 = min(canvas.width - 1, Int((max(g.tip.x, g.end.x, start.tip.x, start.end.x) + reach).rounded(.up)))
        let y1 = min(canvas.height - 1, Int((max(g.tip.y, g.end.y, start.tip.y, start.end.y) + reach).rounded(.up)))
        guard x0 <= x1, y0 <= y1 else { return }
        canvas.markDirty(x0, y0, x1, y1)
        let rowLen = (x1 - x0 + 1) * 3
        let rows = y1 - y0 + 1
        let base = UnsafeMutablePointer<Float>.allocate(capacity: rowLen * rows)
        let acc = UnsafeMutablePointer<Float>.allocate(capacity: rowLen * rows)
        defer {
            base.deallocate()
            acc.deallocate()
        }
        let rowBytes = rowLen * MemoryLayout<Float>.stride
        memset(acc, 0, rowBytes * rows)
        let rgb = canvas.rgb
        var r = 0
        while r < rows {
            memcpy(base + r * rowLen, rgb + ((y0 + r) * canvas.width + x0) * 3, rowBytes)
            r += 1
        }
        var step = 0
        while step < steps {
            var sub = pen
            let back = 1 - Double(step) / Double(steps - 1)
            sub.tip = (g.tip - motion * back) / imageSize
            paint(PenGeometry(sub, imageSize: imageSize), pen: sub, into: canvas)
            r = 0
            while r < rows {
                let row = rgb + ((y0 + r) * canvas.width + x0) * 3
                let a = acc + r * rowLen
                var i = 0
                while i < rowLen {
                    a[i] += row[i]
                    i += 1
                }
                memcpy(row, base + r * rowLen, rowBytes)
                r += 1
            }
            step += 1
        }
        let inv = 1 / Float(steps)
        r = 0
        while r < rows {
            let row = rgb + ((y0 + r) * canvas.width + x0) * 3
            let a = acc + r * rowLen
            var i = 0
            while i < rowLen {
                row[i] = a[i] * inv
                i += 1
            }
            r += 1
        }
    }

    /// Anti-aliased capsule tip → grip → tail end with a conical dark nib over the last ~8% and cylindrical shading.
    static func paint(_ g: PenGeometry, pen: PenSpec, into canvas: FloatCanvas) {
        let w = canvas.width
        let h = canvas.height
        let reach = g.radius + 2
        let x0 = max(0, Int((min(g.tip.x, g.end.x) - reach).rounded(.down)))
        let y0 = max(0, Int((min(g.tip.y, g.end.y) - reach).rounded(.down)))
        let x1 = min(w - 1, Int((max(g.tip.x, g.end.x) + reach).rounded(.up)))
        let y1 = min(h - 1, Int((max(g.tip.y, g.end.y) + reach).rounded(.up)))
        guard x0 <= x1, y0 <= y1 else { return }
        canvas.markDirty(x0, y0, x1, y1)
        let ax = g.axis.x
        let ay = g.axis.y
        let len = g.length
        let total = g.length + g.tail
        let rBody = g.radius
        let rApex = g.apexRadius
        let cone = g.coneLength
        let body: (Float, Float, Float) = (Float(pen.bodyColor.r), Float(pen.bodyColor.g), Float(pen.bodyColor.b))
        let marker = pen.tipMarkerColor.map { (Float($0.r), Float($0.g), Float($0.b)) }
        let bandEnd = cone + max(0.07 * len, 3)
        let coneSlope = 1 / max(cone - rApex, 1e-9)
        let rgb = canvas.rgb
        var y = y0 - 1
        while y < y1 {
            y += 1
            let py = Double(y) + 0.5 - g.tip.y
            var x = x0 - 1
            while x < x1 {
                x += 1
                let px = Double(x) + 0.5 - g.tip.x
                let s = px * ax + py * ay
                let perp = py * ax - px * ay
                let d = perp < 0 ? -perp : perp
                var radius = rBody
                var cov = 0.0
                if s >= rApex && s <= total {
                    radius = s < cone ? rApex + (rBody - rApex) * (s - rApex) * coneSlope : rBody
                    cov = radius - d + 0.5
                }
                let cx = px - ax * rApex
                let cy = py - ay * rApex
                let capApex = rApex - (cx * cx + cy * cy).squareRoot() + 0.5
                if capApex > cov { cov = capApex }
                let gx = px - ax * total
                let gy = py - ay * total
                let capGrip = rBody - (gx * gx + gy * gy).squareRoot() + 0.5
                if capGrip > cov { cov = capGrip }
                if cov <= 0 { continue }
                if cov > 1 { cov = 1 }
                let base: (Float, Float, Float)
                if s < cone {
                    base = nibColor
                } else if let marker, s < bandEnd {
                    base = marker
                } else {
                    base = body
                }
                let rr = radius > 0.5 ? radius : 0.5
                let q = d < rr ? d / rr : 1
                var f = 0.70 + 0.30 * (1 - q * q).squareRoot()
                var hl = perp / rr - 0.3
                if hl < 0 { hl = -hl }
                if hl < 0.15 { f += 0.18 * (1 - hl / 0.15) }
                let ff = Float(f)
                let a = Float(cov)
                let j = (y * w + x) * 3
                rgb[j] += (base.0 * ff - rgb[j]) * a
                rgb[j + 1] += (base.1 * ff - rgb[j + 1]) * a
                rgb[j + 2] += (base.2 * ff - rgb[j + 2]) * a
            }
        }
    }
}

// MARK: - Desk

/// Float RGB buffer owned by the desk cache (immutable once stored).
final class FloatBuffer: @unchecked Sendable {
    let pointer: UnsafeMutablePointer<Float>
    let count: Int

    init(copying source: UnsafePointer<Float>, count: Int) {
        self.count = count
        pointer = .allocate(capacity: count)
        memcpy(pointer, source, count * MemoryLayout<Float>.stride)
    }

    deinit { pointer.deallocate() }
}

/// Painted desks, and each one's blurred version per blur sigma, keyed by texture, frame size and (for the textures
/// that slide) page offset. A scripted scenario renders the same desk every frame, so the desk is painted once and the
/// blur only recomputes what was drawn over it. A desk, and a blurred version for a given sigma, is stored on its
/// second request (one-off desks and blurs, like the per-scene random wood and blur of the pen-tip sweeps, are never
/// copied); least recently used desks are evicted. Entries are
/// immutable except `blurred`, which is guarded by the cache lock; cached and freshly painted desks are the same
/// pixels, so caching never changes a rendered frame.
final class DeskCache: @unchecked Sendable {
    static let shared = DeskCache()
    /// Desks kept (each about 8 MB at 960×720, plus 8 MB per blurred version).
    static let capacity = 16
    /// Desk keys remembered for the second-request rule.
    static let seenCapacity = 512

    struct Key: Hashable {
        var kind: UInt8
        var a: UInt64 = 0
        var b: UInt64 = 0
        var width: Int
        var height: Int
        var offsetX: UInt64 = 0
        var offsetY: UInt64 = 0

        /// A painter-internal layer (kinds 6+) that depends on the frame size only.
        init(base kind: UInt8, width: Int, height: Int) {
            self.kind = kind
            self.width = width
            self.height = height
        }

        init(_ texture: DeskTexture, offset: Vec2, width: Int, height: Int) {
            self.width = width
            self.height = height
            var slides = false
            switch texture {
            case .plain(let gray):
                kind = 0
                a = UInt64(gray)
            case .paper:
                kind = 1
            case .ruledPaper(let spacing):
                kind = 2
                a = spacing.bitPattern
                slides = true
            case .wood(let seed):
                kind = 3
                a = seed
            case .linedPaper(let seed, let marginX):
                kind = marginX == nil ? 4 : 5
                a = seed
                b = marginX?.bitPattern ?? 0
                slides = true
            }
            if slides {
                offsetX = offset.x.bitPattern
                offsetY = offset.y.bitPattern
            }
        }
    }

    final class Entry: @unchecked Sendable {
        let key: Key
        let desk: FloatBuffer
        /// Blurred desk by sigma bit pattern, oldest first (guarded by the cache lock).
        var blurred: [(sigma: UInt64, buffer: FloatBuffer)] = []
        /// Sigmas requested once (a blurred desk is stored on the second request, like a desk).
        var requested: Set<UInt64> = []

        init(key: Key, desk: FloatBuffer) {
            self.key = key
            self.desk = desk
        }
    }

    private let lock = NSLock()
    private var entries: [Key: Entry] = [:]
    private var order: [Key] = []
    private var seen: Set<Key> = []
    private var seenOrder: [Key] = []

    /// Paints `texture` into a fresh `canvas` (copied from the cache when stored). Returns the cached desk the canvas
    /// now equals except on its dirty spans (the desk itself, or the page under sliding rules), or nil.
    func paint(_ texture: DeskTexture, offset: Vec2, into canvas: FloatCanvas) -> Entry? {
        let key = Key(texture, offset: offset, width: canvas.width, height: canvas.height)
        return paint(key, into: canvas) { DeskPainter.paint(texture, offset: offset, into: $0) }
    }

    /// Fills a fresh `canvas` with the layer `key`. When it is not cached, `painter` paints it and returns the cached
    /// layer it painted over (marking the canvas dirty wherever it differs from it), or nil.
    func paint(_ key: Key, into canvas: FloatCanvas, painter: (FloatCanvas) -> Entry?) -> Entry? {
        let count = canvas.width * canvas.height * 3
        lock.lock()
        if let entry = entries[key] {
            if let i = order.firstIndex(of: key) {
                order.remove(at: i)
                order.append(key)
            }
            lock.unlock()
            memcpy(canvas.rgb, entry.desk.pointer, count * MemoryLayout<Float>.stride)
            return entry
        }
        let store = seen.contains(key)
        if !store {
            seen.insert(key)
            seenOrder.append(key)
            if seenOrder.count > Self.seenCapacity { seen.remove(seenOrder.removeFirst()) }
        }
        lock.unlock()
        let base = painter(canvas)
        guard store else { return base }
        let entry = Entry(key: key, desk: FloatBuffer(copying: canvas.rgb, count: count))
        canvas.clearDirty()
        lock.lock()
        defer { lock.unlock() }
        if let existing = entries[key] { return existing }
        entries[key] = entry
        order.append(key)
        if order.count > Self.capacity { entries[order.removeFirst()] = nil }
        return entry
    }

    /// Blurred versions kept per desk.
    static let sigmasPerDesk = 3

    /// `entry`'s desk blurred like a frame (`FloatCanvas.gaussianBlur(sigma:)`); nil the first time `sigma` is
    /// requested (scenes with a one-off blur blur the whole frame instead of blurring the desk as well).
    func blurred(_ entry: Entry, sigma: Double) -> FloatBuffer? {
        let k = sigma.bitPattern
        lock.lock()
        if let b = entry.blurred.first(where: { $0.sigma == k }) {
            lock.unlock()
            return b.buffer
        }
        guard entry.requested.contains(k) else {
            entry.requested.insert(k)
            lock.unlock()
            return nil
        }
        lock.unlock()
        let canvas = FloatCanvas(width: entry.key.width, height: entry.key.height)
        memcpy(canvas.rgb, entry.desk.pointer, entry.desk.count * MemoryLayout<Float>.stride)
        canvas.gaussianBlur(sigma: sigma)
        let b = FloatBuffer(copying: canvas.rgb, count: entry.desk.count)
        lock.lock()
        defer { lock.unlock() }
        if let existing = entry.blurred.first(where: { $0.sigma == k }) { return existing.buffer }
        entry.blurred.append((k, b))
        if entry.blurred.count > Self.sigmasPerDesk { entry.blurred.removeFirst() }
        return b
    }
}

enum DeskPainter {
    /// Paints `texture` into a fresh `canvas`; returns the cached page the sliding textures paint their rules over
    /// (the canvas is marked dirty where the rules differ from it), nil for the others.
    @discardableResult
    static func paint(_ texture: DeskTexture, offset: Vec2 = .zero, into canvas: FloatCanvas) -> DeskCache.Entry? {
        switch texture {
        case .plain(let gray):
            var value = Float(gray)
            memset_pattern4(canvas.rgb, &value, canvas.width * canvas.height * 3 * MemoryLayout<Float>.stride)
            return nil
        case .paper:
            paintPaper(canvas)
            return nil
        case .ruledPaper(let spacing):
            // The page under the rules does not slide: reuse it.
            let page = DeskCache.shared.paint(.paper, offset: .zero, into: canvas)
            paintRules(canvas, spacing: spacing, offset: offset)
            return page
        case .wood(let seed):
            paintWood(canvas, seed: seed)
            return nil
        case .linedPaper(let seed, let marginX):
            return paintLinedPaper(canvas, seed: seed, marginX: marginX, offset: offset)
        }
    }

    private static func paintPaper(_ canvas: FloatCanvas) {
        let w = canvas.width
        let h = canvas.height
        let cx = Double(w) / 2
        let cy = Double(h) / 2
        let rgb = canvas.rgb
        var y = 0 - 1
        while y < h - 1 {
            y += 1
            let ny = (Double(y) + 0.5 - cy) / cy
            var x = 0 - 1
            while x < w - 1 {
                x += 1
                let nx = (Double(x) + 0.5 - cx) / cx
                let f = Float(1 - 0.06 * (nx * nx + ny * ny))
                let j = (y * w + x) * 3
                rgb[j] = 236 * f
                rgb[j + 1] = 234 * f
                rgb[j + 2] = 227 * f
            }
        }
    }

    /// Faint blue-gray rules (≈ 1.5 px, ~12 % darker) every `spacing` pixels and a red margin line 90 px from the left,
    /// shifted by `offset`; anti-aliased by distance so sub-pixel offsets move them smoothly.
    private static func paintRules(_ canvas: FloatCanvas, spacing: Double, offset: Vec2) {
        let w = canvas.width
        let h = canvas.height
        let rgb = canvas.rgb
        let step = max(spacing, 4)
        let marginX = 90 + offset.x
        // Away from a rule only the margin columns change (every other factor is exactly 1).
        var marginFirst = 0
        var marginLast = w - 1
        if marginX.isFinite && abs(marginX) < 1e9 {
            marginFirst = max(0, Int((marginX - 2).rounded(.down)))
            marginLast = min(w - 1, Int((marginX + 1).rounded(.up)))
        }
        var y = 0
        while y < h {
            let py = Double(y) + 0.5 - offset.y
            let k = (py / step).rounded()
            let ruleDistance = abs(py - k * step)
            let rule = Float(max(0, 1 - max(ruleDistance - 0.25, 0) / 1))
            var x = rule > 0 ? 0 : marginFirst
            let last = rule > 0 ? w - 1 : marginLast
            canvas.markDirty(row: y, x, last)
            while x <= last {
                let marginDistance = abs(Double(x) + 0.5 - marginX)
                let margin = Float(max(0, 1 - max(marginDistance - 0.25, 0) / 1))
                let j = (y * w + x) * 3
                let ruleShade = 1 - 0.12 * rule
                rgb[j] *= ruleShade * (1 - 0.05 * margin)
                rgb[j + 1] *= ruleShade * (1 - 0.3 * margin)
                rgb[j + 2] *= (1 - 0.06 * rule) * (1 - 0.3 * margin)
                x += 1
            }
            y += 1
        }
    }

    /// Lined notebook paper: pinkish-gray base with a soft vignette, faint gray-blue ruled lines (~3.6 px, 7 % darker)
    /// every 24–27 px tilted by up to ±2°, and a red margin line (at `marginX`, else 140–200 px from the left edge).
    /// Rules and margin are shifted by `offset` (the page sliding).
    /// Rules and margin of `paintLinedPaper` (the per-seed layout, shifted by the page offset).
    private struct LinedLayout {
        var pitch: Double
        var phase: Double
        var margin: Double
        var slope: Double
        var offset: Vec2
        var cx: Double
        var cy: Double
    }

    private static func paintLinedPaper(_ canvas: FloatCanvas, seed: UInt64, marginX: Double?, offset: Vec2)
        -> DeskCache.Entry?
    {
        var rng = SeededRandom(seed: SeededRandom.mix(seed &+ 0x51A3))
        let pitch = 24 + rng.nextUnit() * 3
        let tilt = (rng.nextUnit() * 2 - 1) * 2 * Double.pi / 180
        let phase = rng.nextUnit() * pitch
        let defaultMargin = 140 + rng.nextUnit() * 60
        let margin = (marginX ?? defaultMargin) + offset.x
        let w = canvas.width
        let h = canvas.height
        let layout = LinedLayout(
            pitch: pitch, phase: phase, margin: margin, slope: tan(tilt), offset: offset, cx: Double(w) / 2,
            cy: Double(h) / 2)
        guard offset.x.isFinite, offset.y.isFinite, margin.isFinite, abs(margin) < 1e9 else {
            var y = 0
            while y < h {
                paintLinedSpan(canvas, y: y, x0: 0, x1: w - 1, layout)
                y += 1
            }
            return nil
        }
        // The vignetted page (the same for every seed and offset), then only the 16-px chunks a ruled line or the
        // margin can reach: elsewhere a pixel is exactly the page (line and margin weights are 0).
        let page = DeskCache.shared.paint(DeskCache.Key(base: 6, width: w, height: h), into: canvas) {
            paintLinedBase($0)
            return nil
        }
        let chunk = 16
        // Within a chunk the line coordinate moves by at most |slope| per pixel from the chunk center (≤ 8 px away).
        let reach = abs(layout.slope) * Double(chunk) + 1e-6
        var y = 0
        while y < h {
            var xa = 0
            while xa < w {
                let xb = min(xa + chunk - 1, w - 1)
                let center = (Double(xa) + Double(xb)) / 2 + 0.5
                let v = Double(y) + 0.5 - offset.y - layout.slope * (center - offset.x - layout.cx) - phase
                var d = v.truncatingRemainder(dividingBy: pitch)
                if d < 0 { d += pitch }
                d = min(d, pitch - d)
                let nearLine = d - reach < 1.8 + 1e-6
                let nearMargin = margin > Double(xa) - 3 && margin < Double(xb) + 4
                if nearLine || nearMargin { paintLinedSpan(canvas, y: y, x0: xa, x1: xb, layout) }
                xa += chunk
            }
            y += 1
        }
        return page
    }

    /// The lined page without rules or margin.
    private static func paintLinedBase(_ canvas: FloatCanvas) {
        let w = canvas.width
        let h = canvas.height
        let cx = Double(w) / 2
        let cy = Double(h) / 2
        let rgb = canvas.rgb
        var y = 0
        while y < h {
            let ny = (Double(y) + 0.5 - cy) / cy
            var x = 0
            while x < w {
                let px = Double(x) + 0.5
                let nx = (px - cx) / cx
                let f = Float(1 - 0.08 * (nx * nx + ny * ny))
                let j = (y * w + x) * 3
                rgb[j] = 212 * f
                rgb[j + 1] = 202 * f
                rgb[j + 2] = 205 * f
                x += 1
            }
            y += 1
        }
    }

    /// Lined-paper pixels `x0...x1` of row `y`, rules and margin included.
    private static func paintLinedSpan(_ canvas: FloatCanvas, y: Int, x0: Int, x1: Int, _ layout: LinedLayout) {
        let w = canvas.width
        let rgb = canvas.rgb
        let cx = layout.cx
        let offset = layout.offset
        let slope = layout.slope
        let pitch = layout.pitch
        let phase = layout.phase
        let margin = layout.margin
        let ny = (Double(y) + 0.5 - layout.cy) / layout.cy
        canvas.markDirty(row: y, x0, x1)
        var x = x0
        while x <= x1 {
            let px = Double(x) + 0.5
            let nx = (px - cx) / cx
            let f = Float(1 - 0.08 * (nx * nx + ny * ny))
            var r: Float = 212 * f
            var g: Float = 202 * f
            var b: Float = 205 * f
            // Distance to the nearest ruled line (lines run along x, tilted).
            let v = Double(y) + 0.5 - offset.y - slope * (px - offset.x - cx) - phase
            var d = v.truncatingRemainder(dividingBy: pitch)
            if d < 0 { d += pitch }
            d = min(d, pitch - d)
            let line = Float(max(0, min(1, 1.8 - d)))
            if line > 0 {
                let k = 1 - 0.07 * line
                r *= k * 0.97
                g *= k
                b *= k * 1.02
            }
            let m = Float(max(0, min(1, 1.3 - abs(px - margin))))
            if m > 0 {
                r += (200 * f - r) * m
                g += (120 * f - g) * m
                b += (125 * f - b) * m
            }
            let j = (y * w + x) * 3
            rgb[j] = r
            rgb[j + 1] = g
            rgb[j + 2] = b
            x += 1
        }
    }

    /// Smooth 2D value noise in [-1, 1] (only evaluated on the coarse lattice, so speed is irrelevant).
    static func valueNoise(_ x: Double, _ y: Double, seed: UInt64) -> Double {
        let fx = x.rounded(.down)
        let fy = y.rounded(.down)
        let ix = Int64(fx)
        let iy = Int64(fy)
        func lattice(_ i: Int64, _ j: Int64) -> Double {
            let hsh = SeededRandom.mix(
                UInt64(bitPattern: i) &* 0x9E37_79B9_7F4A_7C15 ^ UInt64(bitPattern: j) &* 0xC2B2_AE3D_27D4_EB4F
                    ^ seed)
            return Double(hsh >> 11) * 0x1p-52 - 1
        }
        let tx = x - fx
        let ty = y - fy
        let sx = tx * tx * (3 - 2 * tx)
        let sy = ty * ty * (3 - 2 * ty)
        let a = lattice(ix, iy) + (lattice(ix + 1, iy) - lattice(ix, iy)) * sx
        let b = lattice(ix, iy + 1) + (lattice(ix + 1, iy + 1) - lattice(ix, iy + 1)) * sx
        return a + (b - a) * sy
    }

    /// Dim warm-brown wood with horizontal grain: low-frequency tone blotches, domain-warped grain bands and
    /// fine grain lines, a slight side vignette and light falloff toward the user (bottom of the frame).
    private static func paintWood(_ canvas: FloatCanvas, seed: UInt64) {
        let w = canvas.width
        let h = canvas.height
        let cell = 16
        let gw = (w + 4) / cell + 2
        let gh = h / cell + 2
        let s = SeededRandom.mix(seed &+ 0x77D3_A1B4)
        // Coarse lattice channels, bilinearly interpolated per pixel: tone, warp, fine warp, grain contrast.
        let lat = UnsafeMutablePointer<Double>.allocate(capacity: gw * gh * 4)
        defer { lat.deallocate() }
        for j in 0..<gh {
            for i in 0..<gw {
                let x = Double(i * cell)
                let y = Double(j * cell)
                let o = (j * gw + i) * 4
                lat[o] =
                    0.65 * valueNoise(x / 260, y / 150, seed: s ^ 1) + 0.35 * valueNoise(x / 95, y / 60, seed: s ^ 2)
                lat[o + 1] =
                    10 * valueNoise(x / 280, y / 120, seed: s ^ 3) + 3 * valueNoise(x / 70, y / 40, seed: s ^ 4)
                lat[o + 2] = 2.5 * valueNoise(x / 55, y / 28, seed: s ^ 5)
                lat[o + 3] = 0.8 + 0.35 * valueNoise(x / 190, y / 90, seed: s ^ 6)
            }
        }
        // 1D grain profile table, sampled at warped row coordinates.
        var rng = SeededRandom(seed: s ^ 0xABCD_EF01)
        let tab = UnsafeMutablePointer<Double>.allocate(capacity: 4096)
        defer { tab.deallocate() }
        for i in 0..<4096 { tab[i] = rng.nextUnit() * 2 - 1 }
        let dark: (Float, Float, Float) = (66, 46, 31)
        let span: (Float, Float, Float) = (108 - 66, 80 - 46, 57 - 31)
        let stride = 4
        let invStride = 1 / Float(stride)
        let samples = (w - 1) / stride + 2
        let sampleF = UnsafeMutablePointer<Float>.allocate(capacity: samples)
        let sampleQ = UnsafeMutablePointer<Float>.allocate(capacity: samples)
        defer {
            sampleF.deallocate()
            sampleQ.deallocate()
        }
        let rgb = canvas.rgb
        let rowBuf = UnsafeMutablePointer<Double>.allocate(capacity: gw * 4)
        defer { rowBuf.deallocate() }
        let half = Double(w) / 2
        var y = 0 - 1
        while y < h - 1 {
            y += 1
            let j0 = y / cell
            let ty = Double(y - j0 * cell) / Double(cell)
            var k = 0 - 1
            while k < (gw * 4) - 1 {
                k += 1
                let a = lat[j0 * gw * 4 + k]
                rowBuf[k] = a + (lat[(j0 + 1) * gw * 4 + k] - a) * ty
            }
            let falloff = 1.0 - 0.24 * Double(y) / Double(h)
            let yd = Double(y) + 0.5
            // Grain varies slowly along x, so evaluate every `stride` pixels and interpolate.
            var si = 0 - 1
            while si < samples - 1 {
                si += 1
                let x = si * stride
                let i0 = x / cell
                let tx = Double(x - i0 * cell) / Double(cell)
                let o = i0 * 4
                let tone = rowBuf[o] + (rowBuf[o + 4] - rowBuf[o]) * tx
                let warp = rowBuf[o + 1] + (rowBuf[o + 5] - rowBuf[o + 1]) * tx
                let warp2 = rowBuf[o + 2] + (rowBuf[o + 6] - rowBuf[o + 2]) * tx
                let contrast = rowBuf[o + 3] + (rowBuf[o + 7] - rowBuf[o + 3]) * tx
                let u = yd + warp
                // Broad grain bands (~7 px) and fine grain lines (~2 px).
                let ua = u / 7.0
                var ia = Int(ua)
                if Double(ia) > ua { ia -= 1 }
                var ta = ua - Double(ia)
                ta = ta * ta * (3 - 2 * ta)
                ia &= 4095
                let bandA = tab[ia] + (tab[(ia + 1) & 4095] - tab[ia]) * ta
                let ub = (u + warp2) / 2.1 + 1531
                var ib = Int(ub)
                if Double(ib) > ub { ib -= 1 }
                var tb = ub - Double(ib)
                tb = tb * tb * (3 - 2 * tb)
                ib &= 4095
                let bandB = tab[ib] + (tab[(ib + 1) & 4095] - tab[ib]) * tb
                let grain = 0.6 * bandA + 0.4 * bandB * (bandB < 0 ? -bandB : bandB)
                let v = 0.38 * tone + 0.62 * contrast * grain
                var q = 0.5 + 0.45 * v
                q = q < 0 ? 0 : (q > 1 ? 1 : q)
                let nx = (Double(x) + 0.5 - half) / half
                let f = falloff * (1 - 0.07 * nx * nx)
                sampleF[si] = Float(f)
                sampleQ[si] = Float(f * q)
            }
            var jj = y * w * 3
            var x = 0 - 1
            while x < w - 1 {
                x += 1
                let si = x / stride
                let t = Float(x - si * stride) * invStride
                let f = sampleF[si] + (sampleF[si + 1] - sampleF[si]) * t
                let fq = sampleQ[si] + (sampleQ[si + 1] - sampleQ[si]) * t
                rgb[jj] = dark.0 * f + span.0 * fq
                rgb[jj + 1] = dark.1 * f + span.1 * fq
                rgb[jj + 2] = dark.2 * f + span.2 * fq
                jj += 3
            }
        }
    }
}
