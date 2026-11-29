import DeskNotesCore
import Foundation

/// Deterministic software renderer for synthetic Desk View frames.
///
/// Layer order: desk → ink → shadows (pen + hands, multiplied onto the desk) → hands (and `extraSkin`) → pen
/// (optionally motion-blurred) → index finger again when `penUnderIndexFinger` → optical Gaussian blur → ambient +
/// sensor noise. All geometry is in pixel space with pixel centers at integer + 0.5. Identical specs give
/// bit-identical output.
public enum SceneRenderer {
    /// Renders `spec` and returns the image with its ground truth.
    public static func render(_ spec: SceneSpec) -> RenderedScene {
        let width = max(1, spec.size.width)
        let height = max(1, spec.size.height)
        let imageSize = Vec2(Double(width), Double(height))
        let canvas = FloatCanvas(width: width, height: height)
        DeskPainter.paint(spec.desk, offset: spec.deskOffset, into: canvas)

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
        mask.blend(into: canvas, color: inkColor, alpha: 0.92)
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
        if spec.blurSigma > 0 { canvas.gaussianBlur(sigma: spec.blurSigma) }

        let image = canvas.quantize(ambient: light.ambient, noiseSigma: spec.noiseSigma, seed: spec.seed)
        return RenderedScene(
            image: image,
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
final class FloatCanvas {
    let width: Int
    let height: Int
    let rgb: UnsafeMutablePointer<Float>

    init(width: Int, height: Int) {
        self.width = width
        self.height = height
        rgb = .allocate(capacity: width * height * 3)
        rgb.initialize(repeating: 0, count: width * height * 3)
    }

    deinit { rgb.deallocate() }

    /// Separable Gaussian blur (kernel truncated at ±2σ, renormalized, edges clamped).
    func gaussianBlur(sigma: Double) {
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
        Self.blurPass(
            from: rgb, to: tmp, count: width, lines: height, step: 3, lineStride: width * 3,
            weights: weights, radius: radius)
        Self.blurPass(
            from: tmp, to: rgb, count: height, lines: width, step: width * 3, lineStride: 3,
            weights: weights, radius: radius)
    }

    /// 1D convolution of interleaved RGB along `lines` lines of `count` pixels (`step` floats apart).
    private static func blurPass(
        from src: UnsafeMutablePointer<Float>, to dst: UnsafeMutablePointer<Float>, count: Int, lines: Int,
        step: Int, lineStride: Int, weights: UnsafeMutablePointer<Float>, radius: Int
    ) {
        let last = count - 1
        // Unrolled 5-tap interior path for the common sigma ≈ 1 kernel (the -Onone tap loop is the hot spot).
        let fast = radius == 2
        let w0 = weights[0]
        let w1 = weights[1]
        let w2 = weights[2]
        let s2 = 2 * step
        var line = 0
        while line < lines {
            let s = src + line * lineStride
            let d = dst + line * lineStride
            var i = 0
            while i < count {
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
            line += 1
        }
    }

    /// Applies ambient light and seeded gaussian sensor noise, then converts to BGRA bytes.
    func quantize(ambient: Double, noiseSigma: Double, seed: UInt64) -> BGRAImage {
        let count = width * height
        let gauss = UnsafeMutablePointer<Float>.allocate(capacity: 4096)
        defer { gauss.deallocate() }
        var rng = SeededRandom(seed: seed ^ 0x5DEE_CE66_D1CE_F00D)
        for i in 0..<4096 { gauss[i] = noiseSigma > 0 ? Float(rng.nextGaussian() * noiseSigma) : 0 }
        let amb = Float(max(ambient, 0))
        let noisy = noiseSigma > 0
        var state = SeededRandom.mix(seed &+ 0x1234_5678_9ABC_DEF1)
        let src = rgb
        let out = UnsafeMutablePointer<UInt8>.allocate(capacity: count * 4)
        defer { out.deallocate() }
        var i = 0
        while i < count {
            var r = src[i * 3] * amb
            var g = src[i * 3 + 1] * amb
            var b = src[i * 3 + 2] * amb
            if noisy {
                state &+= 0x9E37_79B9_7F4A_7C15
                var z = state
                z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
                z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
                z ^= z >> 31
                r += gauss[Int(z & 4095)]
                g += gauss[Int((z >> 16) & 4095)]
                b += gauss[Int((z >> 32) & 4095)]
            }
            r += 0.5
            g += 0.5
            b += 0.5
            r = r < 0 ? 0 : (r > 255 ? 255 : r)
            g = g < 0 ? 0 : (g > 255 ? 255 : g)
            b = b < 0 ? 0 : (b > 255 ? 255 : b)
            out[i * 4] = UInt8(b)
            out[i * 4 + 1] = UInt8(g)
            out[i * 4 + 2] = UInt8(r)
            out[i * 4 + 3] = 255
            i += 1
        }
        let pixels = Array(UnsafeBufferPointer(start: out, count: count * 4))
        return BGRAImage(width: width, height: height, pixels: pixels)
    }
}

/// Union-of-shapes coverage mask (max-combined, so overlaps never double-darken), with an optional shade
/// channel and a dirty rectangle so blending only touches pixels that were drawn.
final class CoverageLayer {
    let width: Int
    let height: Int
    let cov: UnsafeMutablePointer<Float>
    let shade: UnsafeMutablePointer<Float>?
    private var minX = Int.max
    private var minY = Int.max
    private var maxX = -1
    private var maxY = -1

    init(width: Int, height: Int, withShade: Bool) {
        self.width = width
        self.height = height
        cov = .allocate(capacity: width * height)
        cov.initialize(repeating: 0, count: width * height)
        if withShade {
            let s = UnsafeMutablePointer<Float>.allocate(capacity: width * height)
            s.initialize(repeating: 0, count: width * height)
            shade = s
        } else {
            shade = nil
        }
    }

    deinit {
        cov.deallocate()
        shade?.deallocate()
    }

    private func clip(_ x0: Double, _ y0: Double, _ x1: Double, _ y1: Double) -> (Int, Int, Int, Int)? {
        guard x1.isFinite, y1.isFinite, x0.isFinite, y0.isFinite else { return nil }
        let ix0 = max(0, Int(max(x0, -1).rounded(.down)))
        let iy0 = max(0, Int(max(y0, -1).rounded(.down)))
        let ix1 = min(width - 1, Int(min(x1, Double(width)).rounded(.up)))
        let iy1 = min(height - 1, Int(min(y1, Double(height)).rounded(.up)))
        guard ix0 <= ix1, iy0 <= iy1 else { return nil }
        minX = min(minX, ix0)
        minY = min(minY, iy0)
        maxX = max(maxX, ix1)
        maxY = max(maxY, iy1)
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
        var y = y0 - 1
        while y < y1 {
            y += 1
            let py = Double(y) + 0.5 - ay
            var x = x0 - 1
            while x < x1 {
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
                var x = x0 - 1
                while x < x1 {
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
        guard maxX >= minX, maxY >= minY else { return }
        let rgb = canvas.rgb
        var y = minY - 1
        while y < maxY {
            y += 1
            var x = minX - 1
            while x < maxX {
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
        guard maxX >= minX, maxY >= minY else { return }
        let rgb = canvas.rgb
        var y = minY - 1
        while y < maxY {
            y += 1
            var x = minX - 1
            while x < maxX {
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
        guard maxX >= minX, maxY >= minY else { return }
        var y = minY - 1
        while y < maxY {
            y += 1
            let row = y * width
            (cov + row + minX).update(repeating: 0, count: maxX - minX + 1)
            shade.map { ($0 + row + minX).update(repeating: 0, count: maxX - minX + 1) }
        }
        minX = .max
        minY = .max
        maxX = -1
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
        let rowLen = (x1 - x0 + 1) * 3
        let rows = y1 - y0 + 1
        let base = UnsafeMutablePointer<Float>.allocate(capacity: rowLen * rows)
        let acc = UnsafeMutablePointer<Float>.allocate(capacity: rowLen * rows)
        defer {
            base.deallocate()
            acc.deallocate()
        }
        acc.initialize(repeating: 0, count: rowLen * rows)
        let rgb = canvas.rgb
        var r = 0
        while r < rows {
            (base + r * rowLen).update(from: rgb + ((y0 + r) * canvas.width + x0) * 3, count: rowLen)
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
                row.update(from: base + r * rowLen, count: rowLen)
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

enum DeskPainter {
    static func paint(_ texture: DeskTexture, offset: Vec2 = .zero, into canvas: FloatCanvas) {
        switch texture {
        case .plain(let gray):
            canvas.rgb.update(repeating: Float(gray), count: canvas.width * canvas.height * 3)
        case .paper:
            paintPaper(canvas)
        case .ruledPaper(let spacing):
            paintPaper(canvas)
            paintRules(canvas, spacing: spacing, offset: offset)
        case .wood(let seed):
            paintWood(canvas, seed: seed)
        case .linedPaper(let seed, let marginX):
            paintLinedPaper(canvas, seed: seed, marginX: marginX, offset: offset)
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
        for y in 0..<h {
            let py = Double(y) + 0.5 - offset.y
            let k = (py / step).rounded()
            let ruleDistance = abs(py - k * step)
            let rule = Float(max(0, 1 - max(ruleDistance - 0.25, 0) / 1))
            for x in 0..<w {
                let marginDistance = abs(Double(x) + 0.5 - marginX)
                let margin = Float(max(0, 1 - max(marginDistance - 0.25, 0) / 1))
                let j = (y * w + x) * 3
                let ruleShade = 1 - 0.12 * rule
                rgb[j] *= ruleShade * (1 - 0.05 * margin)
                rgb[j + 1] *= ruleShade * (1 - 0.3 * margin)
                rgb[j + 2] *= (1 - 0.06 * rule) * (1 - 0.3 * margin)
            }
        }
    }

    /// Lined notebook paper: pinkish-gray base with a soft vignette, faint gray-blue ruled lines (~3.6 px, 7 % darker)
    /// every 24–27 px tilted by up to ±2°, and a red margin line (at `marginX`, else 140–200 px from the left edge).
    /// Rules and margin are shifted by `offset` (the page sliding).
    private static func paintLinedPaper(_ canvas: FloatCanvas, seed: UInt64, marginX: Double?, offset: Vec2) {
        var rng = SeededRandom(seed: SeededRandom.mix(seed &+ 0x51A3))
        let pitch = 24 + rng.nextUnit() * 3
        let tilt = (rng.nextUnit() * 2 - 1) * 2 * Double.pi / 180
        let phase = rng.nextUnit() * pitch
        let defaultMargin = 140 + rng.nextUnit() * 60
        let margin = (marginX ?? defaultMargin) + offset.x
        let w = canvas.width
        let h = canvas.height
        let cx = Double(w) / 2
        let cy = Double(h) / 2
        let slope = tan(tilt)
        let rgb = canvas.rgb
        for y in 0..<h {
            let ny = (Double(y) + 0.5 - cy) / cy
            for x in 0..<w {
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
            }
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
