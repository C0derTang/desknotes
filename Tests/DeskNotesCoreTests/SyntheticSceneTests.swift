import DeskNotesCore
import DeskNotesTestSupport
import Foundation
import Testing

// Expectations compare plain typed locals: CI's older compiler times out type-checking mixed-literal arithmetic.
@Suite struct SyntheticSceneTests {
    static let size = Vec2(960, 720)

    /// A realistic writing frame: wood desk, pen-grip hand holding a pen, some ink, sensor noise.
    static func writingSpec(height: Double = 0, desk: DeskTexture = .wood(seed: 7), seed: UInt64 = 3) -> SceneSpec {
        let pen = PenSpec(tip: Vec2(0.42, 0.45), height: height)
        let hand = SyntheticHand.penGripPlacement(for: pen, scale: 340, imageSize: size)
        return SceneSpec(
            desk: desk, pen: pen, hands: [hand], inkPolyline: [Vec2(0.2, 0.4), Vec2(0.3, 0.42), Vec2(0.38, 0.44)],
            seed: seed)
    }

    static func luma(_ img: BGRAImage, _ p: Vec2) -> Double {
        let x = min(max(Int(p.x), 0), img.width - 1)
        let y = min(max(Int(p.y), 0), img.height - 1)
        let c = img.rgb(x: x, y: y)
        return 0.299 * Double(c.r) + 0.587 * Double(c.g) + 0.114 * Double(c.b)
    }

    static func median(_ values: [Double]) -> Double { values.sorted()[values.count / 2] }

    static func isSkin(_ c: (r: UInt8, g: UInt8, b: UInt8)) -> Bool {
        let r = Int(c.r)
        let g = Int(c.g)
        let b = Int(c.b)
        return r > g && g > b && r - b >= 40 && r >= 115
    }

    // MARK: - Determinism

    @Test func seededRandomIsDeterministic() {
        var a = SeededRandom(seed: 42)
        var b = SeededRandom(seed: 42)
        var c = SeededRandom(seed: 43)
        let sa = (0..<64).map { _ in a.next() }
        let sb = (0..<64).map { _ in b.next() }
        let sc = (0..<64).map { _ in c.next() }
        #expect(sa == sb)
        #expect(sa != sc)
        var g = SeededRandom(seed: 9)
        let n = 20_000
        let samples = (0..<n).map { _ in g.nextGaussian() }
        let mean: Double = samples.reduce(0, +) / Double(n)
        let variance: Double = samples.map { ($0 - mean) * ($0 - mean) }.reduce(0, +) / Double(n)
        let meanError: Double = abs(mean)
        let varianceError: Double = abs(variance - 1)
        #expect(meanError < 0.03)
        #expect(varianceError < 0.05)
    }

    @Test func renderIsBitIdenticalForIdenticalSpecs() {
        let a = SceneRenderer.render(Self.writingSpec())
        let b = SceneRenderer.render(Self.writingSpec())
        #expect(a.image == b.image)
        #expect(a.hands == b.hands)
        #expect(a.trueTip == b.trueTip)
        #expect(a.trueTipShadow == b.trueTipShadow)
        let otherNoise = SceneRenderer.render(Self.writingSpec(seed: 4))
        #expect(otherNoise.image != a.image)
        let otherDesk = SceneRenderer.render(Self.writingSpec(desk: .wood(seed: 8)))
        #expect(otherDesk.image != a.image)
    }

    // MARK: - Appearance

    @Test func woodDeskIsDimWarmBrownAndDarkerTowardTheUser() {
        let img = SceneRenderer.render(SceneSpec(desk: .wood(seed: 5))).image
        var sumR = 0.0
        var sumG = 0.0
        var sumB = 0.0
        var sumTop = 0.0
        var sumBottom = 0.0
        var count = 0.0
        var y = 0
        while y < 120 {
            var x = 0
            while x < img.width {
                let c = img.rgb(x: x, y: y)
                sumR += Double(c.r)
                sumG += Double(c.g)
                sumB += Double(c.b)
                sumTop += Self.luma(img, Vec2(Double(x), Double(y)))
                sumBottom += Self.luma(img, Vec2(Double(x), Double(img.height - 1 - y)))
                count += 1
                x += 7
            }
            y += 3
        }
        let redGreenGap: Double = (sumR - sumG) / count
        let greenBlueGap: Double = (sumG - sumB) / count
        let topLuma: Double = sumTop / count
        let bottomDarkening: Double = (sumTop - sumBottom) / count
        // Warm brown: R > G > B with a clear red–blue gap; dim: luma well below mid-gray; darker at the bottom.
        #expect(redGreenGap > 15)
        #expect(greenBlueGap > 10)
        #expect(topLuma > 45)
        #expect(topLuma < 95)
        #expect(bottomDarkening > 5)
        // Visible grain, but low contrast.
        let column = (0..<img.height).map { Self.luma(img, Vec2(480, Double($0))) }
        let mean: Double = column.reduce(0, +) / Double(column.count)
        let variance: Double = column.map { ($0 - mean) * ($0 - mean) }.reduce(0, +) / Double(column.count)
        let sd: Double = variance.squareRoot()
        #expect(sd > 3)
        #expect(sd < 16)
    }

    @Test(arguments: [0.0, 8.0])
    func penTipIsDarkerThanSurroundingDesk(height: Double) {
        for desk in [DeskTexture.wood(seed: 7), .paper] {
            let spec = Self.writingSpec(height: height, desk: desk)
            let scene = SceneRenderer.render(spec)
            let pen = spec.pen!
            let tipPx = pen.tipPixel(imageSize: Self.size)
            var tipLuma = 0.0
            for dy in -1...1 {
                for dx in -1...1 {
                    let offset = Vec2(Double(dx), Double(dy)) * 0.7
                    tipLuma += Self.luma(scene.image, tipPx + pen.axis * 1.5 + offset)
                }
            }
            tipLuma /= 9
            // Desk ring around the tip, skipping the pen body direction.
            var ring: [Double] = []
            for i in 0..<72 {
                let angle = Double(i) * Double.pi / 36
                let dir = Vec2(cos(angle), sin(angle))
                if dir.dot(pen.axis) > 0.6 { continue }
                ring.append(Self.luma(scene.image, tipPx + dir * 26))
            }
            let deskLuma: Double = Self.median(ring)
            let contrast: Double = deskLuma - tipLuma
            #expect(contrast > 12, "tip \(tipLuma) vs desk \(deskLuma)")
        }
    }

    @Test func inkIsDarkOnTheDesk() {
        let spec = SceneSpec(
            desk: .wood(seed: 2), inkPolyline: [Vec2(0.2, 0.5), Vec2(0.6, 0.5)], noiseSigma: 0, blurSigma: 0)
        let img = SceneRenderer.render(spec).image
        let onInk: Double = Self.luma(img, Vec2(400, 360))
        let offInk: Double = Self.luma(img, Vec2(400, 372))
        let nearInk: Double = Self.luma(img, Vec2(400, 364))
        let inkContrast: Double = offInk - onInk
        let edgeContrast: Double = nearInk - onInk
        #expect(inkContrast > 25)
        #expect(edgeContrast > 20)  // ~3 px wide, not a smear
    }

    @Test func blurSoftensEdgesAndConservesEnergy() {
        func profile(blur: Double) -> [Double] {
            let spec = SceneSpec(
                desk: .plain(gray: 128), inkPolyline: [Vec2(0.2, 0.5), Vec2(0.6, 0.5)], noiseSigma: 0,
                blurSigma: blur)
            let img = SceneRenderer.render(spec).image
            return (350..<371).map { 128 - Self.luma(img, Vec2(400, Double($0))) }
        }
        let sharp = profile(blur: 0)
        let soft = profile(blur: 1)
        // Ink is centered on y = 360 (index 10). 3 px from the center: untouched when sharp, darkened when soft.
        let sharpFlank: Double = sharp[13]
        let softFlank: Double = soft[13]
        let sharpPeak: Double = sharp[10]
        let softPeak: Double = soft[10]
        #expect(sharpFlank < 1)
        #expect(softFlank > 1)
        #expect(softPeak < sharpPeak)
        let sharpTotal: Double = sharp.reduce(0, +)
        let softTotal: Double = soft.reduce(0, +)
        let energyError: Double = abs(softTotal - sharpTotal) / sharpTotal
        #expect(energyError < 0.03)
    }

    // MARK: - Shadow geometry

    /// Pen along +x with its shadow falling straight down and no tilt, so the shadow is a parallel copy.
    /// The tip sits on a pixel-center row so a row-wise profile samples the shadow axis exactly.
    static func shadowSpec(height: Double, k: Double, strength: Double = 0.5, blur: Double = 0) -> SceneSpec {
        let pen = PenSpec(
            tip: Vec2(384.0 / 960, 360.5 / 720), height: height, axisAngle: 0, length: 200, bodyWidth: 8,
            gripHeightAboveTip: 0, tailLength: 0)
        let light = LightSpec(direction: Vec2(0, 1), shadowPixelsPerMM: k, shadowStrength: strength)
        return SceneSpec(desk: .plain(gray: 128), light: light, pen: pen, noiseSigma: 0, blurSigma: blur)
    }

    /// Luma lost to the shadow alone: the same scene rendered without and with the shadow.
    static func shadowDarkening(_ spec: SceneSpec) -> (lit: LumaImage, shaded: LumaImage) {
        var unlit = spec
        unlit.light.shadowStrength = 0
        return (SceneRenderer.render(unlit).image.luma(), SceneRenderer.render(spec).image.luma())
    }

    static func darkening(_ pair: (lit: LumaImage, shaded: LumaImage), at p: Vec2) -> Double {
        pair.lit.sample(atPixel: p) - pair.shaded.sample(atPixel: p)
    }

    /// Darkening-weighted centroid of the shadow across the pen (y offsets 7…40 px below the axis at `x`).
    static func shadowCentroid(_ img: BGRAImage, along x: Double, axisY: Double) -> (offset: Double, maxDark: Double) {
        var weight = 0.0
        var moment = 0.0
        var maxDark = 0.0
        var o = 7.0
        while o <= 40 {
            let p = Vec2(x, axisY + o)
            let dark = max(0, 128 - Self.luma(img, p))
            weight += dark
            moment += dark * (Double(Int(p.y)) + 0.5 - axisY)
            maxDark = max(maxDark, dark)
            o += 1
        }
        return (weight > 0 ? moment / weight : 0, maxDark)
    }

    @Test(arguments: [0.0, 1.0])
    func shadowAtContactHidesUnderThePen(blur: Double) {
        let spec = Self.shadowSpec(height: 0, k: 1.5, blur: blur)
        let scene = SceneRenderer.render(spec)
        #expect(scene.penTouching)
        #expect(scene.trueTipShadow == scene.trueTip)
        let pair = Self.shadowDarkening(spec)
        let tip = scene.trueTip! * Self.size
        let axis = spec.pen!.axis
        // Just past the nib (along −axis) the shadow must not show at all.
        for ahead in [0.75, 1.0, 1.5, 2.0, 3.0] {
            let p = tip - axis * ahead
            let dark: Double = Self.darkening(pair, at: p)
            #expect(dark < 3, "darkening \(dark) at \(ahead) px past the tip")
        }
        // Nor beyond the body edge at mid-length.
        let profile = Self.shadowCentroid(scene.image, along: 484, axisY: tip.y)
        #expect(profile.maxDark < 3)
    }

    @Test(arguments: [1.5, 2.0])
    func shadowTipOffsetIsHeightTimesK(k: Double) {
        let spec = Self.shadowSpec(height: 10, k: k)
        let scene = SceneRenderer.render(spec)
        #expect(!scene.penTouching)
        let tip = scene.trueTip! * Self.size
        let shadow = scene.trueTipShadow! * Self.size
        let expected: Double = 10 * k
        let gapError: Double = abs(shadow.distance(to: tip) - expected)
        let lateral: Double = abs(shadow.x - tip.x)
        #expect(gapError < 1e-9)
        #expect(lateral < 1e-9)
        // Image evidence 1: the visible shadow is centered 10·k px off the pen axis (±1 px).
        let profile = Self.shadowCentroid(scene.image, along: 484, axisY: tip.y)
        let centroidError: Double = abs(profile.offset - expected)
        #expect(centroidError <= 1, "measured \(profile.offset)")
        #expect(profile.maxDark > 20)
        // Image evidence 2: the shadow's extremity (50% coverage) is within 0.5 px of trueTipShadow.
        let pair = Self.shadowDarkening(spec)
        let halfCoverage: Double = 128 * spec.light.shadowStrength / 2
        let axis = spec.pen!.axis
        var t = -4.0
        var extremity: Double?
        while t < 6 {
            let dark: Double = Self.darkening(pair, at: shadow + axis * t)
            if dark >= halfCoverage {
                extremity = t
                break
            }
            t += 0.05
        }
        let offset: Double = abs(extremity ?? 99)
        #expect(offset <= 0.5, "shadow extremity \(extremity ?? .nan) px from trueTipShadow")
    }

    @Test func liftedPenShadowSeparatesFromTip() {
        // Default light/pen (k = 1.5): the gap between tip and its shadow grows with height.
        let low = SceneRenderer.render(Self.writingSpec(height: 2))
        let high = SceneRenderer.render(Self.writingSpec(height: 12))
        let gapLow: Double = ((low.trueTipShadow! - low.trueTip!) * Self.size).length
        let gapHigh: Double = ((high.trueTipShadow! - high.trueTip!) * Self.size).length
        let lowError: Double = abs(gapLow - 3)
        let highError: Double = abs(gapHigh - 18)
        #expect(lowError < 1e-6)
        #expect(highError < 1e-6)
    }

    // MARK: - Motion blur

    @Test func penMotionSmearsThePenAlongTheMotion() {
        var still = Self.shadowSpec(height: 0, k: 1.5)
        still.light.shadowStrength = 0
        var moving = still
        moving.penMotion = Vec2(0, 8)
        let a = SceneRenderer.render(still)
        let b = SceneRenderer.render(moving)
        #expect(a.trueTip == b.trueTip)
        func penRows(_ img: BGRAImage) -> Int {
            (330..<391).filter { abs(Self.luma(img, Vec2(484, Double($0))) - 128) > 2 }.count
        }
        let stillRows = penRows(a.image)
        let movingRows = penRows(b.image)
        let widening = movingRows - stillRows
        #expect(widening >= 6)
        #expect(widening <= 10)
        // The smear trails behind (toward the previous positions, above the pen here).
        let trail: Double = abs(Self.luma(b.image, Vec2(484, 354.5)) - 128)
        let ahead: Double = abs(Self.luma(b.image, Vec2(484, 367.5)) - 128)
        #expect(trail > 10)
        #expect(ahead < 2)
    }

    @Test func writingScenarioMotionBlursThePen() {
        let frames = Scenarios.writingStrokes(strokes: Self.letterL, fps: 30, liftHeightMM: 8, seed: 5)
        #expect(frames.first!.spec.penMotion == .zero)
        let stepPerFrame: Double = Scenarios.writingSpeed / 30
        let expected: Double = stepPerFrame * Scenarios.exposureTime * 30
        let drawing = frames.enumerated().filter { i, f in
            // Full resampling steps only: skip each stroke's first frame and its final (shorter) step.
            let prev = i > 0 ? frames[i - 1].strokeIndex : nil
            let next = i + 2 < frames.count ? frames[i + 2].strokeIndex : nil
            return f.strokeIndex != nil && prev == f.strokeIndex && next == f.strokeIndex
        }
        #expect(drawing.count > 20)
        for (_, f) in drawing {
            let smear: Double = f.spec.penMotion.length
            let error: Double = abs(smear - expected)
            #expect(error < 0.05, "smear \(smear) px, expected \(expected)")
        }
    }

    // MARK: - Hands

    static let poses: [SyntheticHandPose] = [.penGrip, .point, .twoFinger(spread: 0.3), .openPalm, .fist]

    @Test(arguments: [0, 1, 2, 3, 4])
    func landmarksLieOnSkin(poseIndex: Int) {
        let pose = Self.poses[poseIndex]
        var spec = SceneSpec(desk: .wood(seed: 11), seed: 1)
        if case .penGrip = pose {
            let pen = PenSpec(tip: Vec2(0.4, 0.4), height: 3)
            spec.pen = pen
            spec.hands = [SyntheticHand.penGripPlacement(for: pen, scale: 340, imageSize: Self.size)]
        } else {
            spec.hands = [(pose: pose, anchor: Vec2(0.5, 0.85), rotation: -0.2, scale: 340)]
        }
        let scene = SceneRenderer.render(spec)
        #expect(scene.hands.count == 1)
        let hand = scene.hands[0]
        #expect(hand.joints.count == 21)
        #expect(hand.chirality == .right)
        var onSkin = 0
        for joint in HandJoint.allCases {
            let jp = hand.joints[joint]!
            #expect(jp.confidence == 0.9)
            let p = jp.location * Self.size
            if Self.isSkin(scene.image.rgb(x: Int(p.x), y: Int(p.y))) { onSkin += 1 }
        }
        let fraction: Double = Double(onSkin) / 21
        #expect(fraction >= 0.9, "\(onSkin)/21 landmarks on skin for \(pose)")
    }

    @Test func woodIsNotMistakenForSkin() {
        let img = SceneRenderer.render(SceneSpec(desk: .wood(seed: 11), seed: 1)).image
        var skin = 0
        var total = 0
        var i = 0
        while i < img.width * img.height {
            if Self.isSkin(img.rgb(x: i % img.width, y: i / img.width)) { skin += 1 }
            total += 1
            i += 97
        }
        let fraction: Double = Double(skin) / Double(total)
        #expect(fraction < 0.01)
    }

    @Test func handScaleIsWristToMiddleTip() {
        let lm = SyntheticHand.pixelLandmarks(
            pose: .openPalm, anchor: Vec2(0.5, 0.9), rotation: 0.4, scale: 300, imageSize: Self.size)
        let lengthError: Double = abs(lm[.wrist]!.distance(to: lm[.middleTip]!) - 300)
        let wristError: Double = lm[.wrist]!.distance(to: Vec2(480, 648))
        #expect(lengthError < 1e-6)
        #expect(wristError < 1e-9)
        // Rotation 0 points the fingers up (away from the user); the thumb is on the left of a right hand.
        let up = SyntheticHand.localLandmarks(.openPalm)
        let middleTipY: Double = up[.middleTip]!.y
        #expect(middleTipY < -0.9)
        #expect(up[.thumbTip]!.x < up[.littleTip]!.x)
    }

    @Test func penGripPinchesTheGripAndPenExitsBetweenThumbAndIndex() {
        let pen = PenSpec(tip: Vec2(0.45, 0.4), axisAngle: 1.1)
        let placement = SyntheticHand.penGripPlacement(for: pen, scale: 340, imageSize: Self.size)
        let lm = SyntheticHand.pixelLandmarks(
            pose: placement.pose, anchor: placement.anchor, rotation: placement.rotation, scale: placement.scale,
            imageSize: Self.size)
        let grip = pen.gripPixel(imageSize: Self.size)
        let thumb = lm[.thumbTip]!
        let index = lm[.indexTip]!
        let pinchError: Double = ((thumb + index) / 2).distance(to: grip)
        let tolerance: Double = 0.04 * 340
        #expect(pinchError < tolerance)
        // Opposite sides of the pen axis.
        let sideThumb: Double = pen.axis.cross(thumb - grip)
        let sideIndex: Double = pen.axis.cross(index - grip)
        let sideProduct: Double = sideThumb * sideIndex
        #expect(sideProduct < 0)
        // The pen leaves the hand toward the tip: tip is farther from the wrist than the pinch.
        let tip = pen.tipPixel(imageSize: Self.size)
        let tipReach: Double = tip.distance(to: lm[.wrist]!)
        let gripReach: Double = grip.distance(to: lm[.wrist]!)
        #expect(tipReach > gripReach)
    }

    // MARK: - Scenarios

    static let letterL: [[Vec2]] = [
        [Vec2(0.35, 0.30), Vec2(0.35, 0.50)],
        [Vec2(0.35, 0.50), Vec2(0.48, 0.50)],
        [Vec2(0.55, 0.30), Vec2(0.55, 0.50)],
    ]

    @Test func writingScenarioHasMonotonicTimeAndNoContactDuringLifts() {
        let frames = Scenarios.writingStrokes(strokes: Self.letterL, fps: 30, liftHeightMM: 8, seed: 5)
        #expect(frames.count > 40)
        let frameInterval: Double = 1.0 / 30
        for (a, b) in zip(frames, frames.dropFirst()) {
            let dt: Double = b.timestamp - a.timestamp
            let dtError: Double = abs(dt - frameInterval)
            #expect(dt > 0)
            #expect(dtError < 1e-9)
        }
        #expect(!frames.first!.penTouching)
        #expect(!frames.last!.penTouching)
        var strokesSeen = Set<Int>()
        var liftsBetween = 0
        var previousStroke: Int?
        for f in frames {
            let height: Double = f.spec.pen!.height
            if let k = f.strokeIndex {
                #expect(f.penTouching)
                #expect(height == 0)
                strokesSeen.insert(k)
                previousStroke = k
            } else {
                #expect(!f.penTouching)
                #expect(height > 0)
                if previousStroke != nil { liftsBetween += 1 }
            }
        }
        #expect(strokesSeen == [0, 1, 2])
        #expect(liftsBetween > 0)
        #expect(frames.last!.spec.inkStrokes.count == 3)
        // Rendered ground truth agrees with the script.
        for (i, f) in frames.enumerated() where i % 6 == 0 {
            let scene = SceneRenderer.render(f.spec)
            #expect(scene.penTouching == f.penTouching)
            #expect(scene.trueTip == f.spec.pen!.tip)
        }
    }

    @Test func writingScenarioKeepsCallerStrokeIndicesAcrossEmptyStrokes() {
        let strokes: [[Vec2]] = [Self.letterL[0], [], Self.letterL[2]]
        let frames = Scenarios.writingStrokes(strokes: strokes, fps: 30, liftHeightMM: 0, seed: 1)
        let seen = Set(frames.compactMap(\.strokeIndex))
        #expect(seen == [0, 2])
        // A zero lift height is clamped to 0.5 mm, so lifted frames still have a real gap.
        let minLift: Double = frames.filter { $0.strokeIndex == nil }.map { $0.spec.pen!.height }.min()!
        #expect(minLift > 0)
        for f in frames {
            guard let k = f.strokeIndex else { continue }
            let tip = f.spec.pen!.tip * Self.size
            let x: Double = strokes[k][0].x * Self.size.x
            let xError: Double = abs(tip.x - x)
            #expect(xError < 1e-6)
        }
    }

    @Test func writingScenarioTipFollowsStrokes() {
        let frames = Scenarios.writingStrokes(strokes: Self.letterL, fps: 30, liftHeightMM: 8, seed: 5)
        let size = Self.size
        for f in frames {
            guard let k = f.strokeIndex else { continue }
            let tip = f.spec.pen!.tip * size
            let a = Self.letterL[k][0] * size
            let b = Self.letterL[k][1] * size
            let t = max(0, min(1, (tip - a).dot(b - a) / (b - a).lengthSquared))
            let error: Double = tip.distance(to: a + (b - a) * t)
            #expect(error < 1e-6)
        }
    }

    @Test func onePointerPanMovesIndexTipFromStartToEnd() {
        let from = Vec2(0.3, 0.4)
        let to = Vec2(0.6, 0.45)
        let frames = Scenarios.onePointerPan(from: from, to: to, frames: 20, fps: 30, seed: 1)
        #expect(frames.count == 20)
        for (a, b) in zip(frames, frames.dropFirst()) { #expect(b.timestamp > a.timestamp) }
        let first = SceneRenderer.render(frames.first!.spec)
        let last = SceneRenderer.render(frames.last!.spec)
        let startError: Double = ((first.hands[0].point(.indexTip)! - from) * Self.size).length
        let endError: Double = ((last.hands[0].point(.indexTip)! - to) * Self.size).length
        #expect(startError < 0.5)
        #expect(endError < 0.5)
        #expect(frames.allSatisfy { $0.spec.pen == nil && !$0.penTouching })
        let tipX = frames.map { SyntheticHand.observation($0.spec.hands[0], imageSize: Self.size).point(.indexTip)!.x }
        #expect(zip(tipX, tipX.dropFirst()).allSatisfy { $0 <= $1 })
    }

    @Test func twoFingerPinchSpreadsAroundFixedCenter() {
        let center = Vec2(0.5, 0.4)
        let frames = Scenarios.twoFingerPinch(
            center: center, startSpread: 0.15, endSpread: 0.45, frames: 15, fps: 30, seed: 2)
        #expect(frames.count == 15)
        for (a, b) in zip(frames, frames.dropFirst()) { #expect(b.timestamp > a.timestamp) }
        var spreads: [Double] = []
        for f in frames {
            let h = SyntheticHand.observation(f.spec.hands[0], imageSize: Self.size)
            let i = h.point(.indexTip)! * Self.size
            let m = h.point(.middleTip)! * Self.size
            let centerError: Double = ((i + m) / 2).distance(to: center * Self.size)
            #expect(centerError < 0.5)
            spreads.append(i.distance(to: m))
        }
        #expect(zip(spreads, spreads.dropFirst()).allSatisfy { $0 <= $1 })
        let startTarget: Double = 0.15 * Scenarios.handScale
        let endTarget: Double = 0.45 * Scenarios.handScale
        let startError: Double = abs(spreads.first! - startTarget)
        let endError: Double = abs(spreads.last! - endTarget)
        #expect(startError < 2)
        #expect(endError < 2)
    }

    // MARK: - Performance

    @Test func rendersFullFrameWithinBudget() {
        var spec = Self.writingSpec()
        spec.penMotion = Vec2(3, 2)
        var best = Duration.seconds(10)
        for _ in 0..<3 {
            let start = ContinuousClock.now
            _ = SceneRenderer.render(spec)
            best = min(best, ContinuousClock.now - start)
        }
        print("rendersFullFrameWithinBudget: best of 3 = \(best)")
        // Generous ceiling: catches order-of-magnitude regressions even when other builds compete for CPU.
        let ceiling = Duration.milliseconds(400)
        #expect(best < ceiling, "render took \(best)")
        // Strict issue budget (< 100 ms at 960×720, debug build) only when DESKNOTES_PERF_STRICT=1.
        if ProcessInfo.processInfo.environment["DESKNOTES_PERF_STRICT"] == "1" {
            let strict = Duration.milliseconds(100)
            #expect(best < strict, "render took \(best)")
        }
    }
}
