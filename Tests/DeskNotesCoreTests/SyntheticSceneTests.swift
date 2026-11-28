import DeskNotesCore
import DeskNotesTestSupport
import Foundation
import Testing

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
        #expect(sa == (0..<64).map { _ in b.next() })
        #expect(sa != (0..<64).map { _ in c.next() })
        var g = SeededRandom(seed: 9)
        let n = 20_000
        let samples = (0..<n).map { _ in g.nextGaussian() }
        let mean = samples.reduce(0, +) / Double(n)
        let variance = samples.map { ($0 - mean) * ($0 - mean) }.reduce(0, +) / Double(n)
        #expect(abs(mean) < 0.03)
        #expect(abs(variance - 1) < 0.05)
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
        var top = (r: 0.0, g: 0.0, b: 0.0, l: 0.0)
        var bottom = 0.0
        var count = 0.0
        var y = 0
        while y < 120 {
            var x = 0
            while x < img.width {
                let c = img.rgb(x: x, y: y)
                top.r += Double(c.r)
                top.g += Double(c.g)
                top.b += Double(c.b)
                top.l += Self.luma(img, Vec2(Double(x), Double(y)))
                bottom += Self.luma(img, Vec2(Double(x), Double(img.height - 1 - y)))
                count += 1
                x += 7
            }
            y += 3
        }
        let meanR = top.r / count
        let meanG = top.g / count
        let meanB = top.b / count
        // Warm brown: R > G > B with a clear red–blue gap; dim: luma well below mid-gray.
        #expect(meanR > meanG + 15 && meanG > meanB + 10)
        #expect(top.l / count > 45 && top.l / count < 95)
        #expect(bottom / count < top.l / count - 5)
        // Visible grain, but low contrast.
        let column = (0..<img.height).map { Self.luma(img, Vec2(480, Double($0))) }
        let mean = column.reduce(0, +) / Double(column.count)
        let sd = (column.map { ($0 - mean) * ($0 - mean) }.reduce(0, +) / Double(column.count)).squareRoot()
        #expect(sd > 3 && sd < 16)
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
                    tipLuma += Self.luma(scene.image, tipPx + pen.axis * 1.5 + Vec2(Double(dx), Double(dy)) * 0.7)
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
            #expect(tipLuma < Self.median(ring) - 12, "tip \(tipLuma) vs desk \(Self.median(ring))")
        }
    }

    @Test func inkIsDarkOnTheDesk() {
        let spec = SceneSpec(desk: .wood(seed: 2), inkPolyline: [Vec2(0.2, 0.5), Vec2(0.6, 0.5)], noiseSigma: 0)
        let img = SceneRenderer.render(spec).image
        let onInk = Self.luma(img, Vec2(400, 360))
        let offInk = Self.luma(img, Vec2(400, 372))
        #expect(onInk < offInk - 25)
        #expect(Self.luma(img, Vec2(400, 364)) > onInk + 20)  // ~3 px wide, not a smear
    }

    // MARK: - Shadow geometry

    /// Pen with its shadow falling perpendicular to the body and no tilt, so the shadow is a parallel copy.
    static func shadowSpec(height: Double, k: Double) -> SceneSpec {
        let pen = PenSpec(
            tip: Vec2(0.4, 0.5), height: height, axisAngle: 0, length: 200, bodyWidth: 8, gripHeightAboveTip: 0,
            tailLength: 0)
        let light = LightSpec(direction: Vec2(0, 1), shadowPixelsPerMM: k, shadowStrength: 0.5)
        return SceneSpec(desk: .plain(gray: 128), light: light, pen: pen, noiseSigma: 0)
    }

    /// Darkening-weighted centroid of the shadow across the pen, measured beyond the pen body.
    static func shadowCentroid(_ img: BGRAImage, along x: Double, axisY: Double) -> (offset: Double, maxDark: Double) {
        var weight = 0.0
        var moment = 0.0
        var maxDark = 0.0
        var o = 7.0
        while o <= 40 {
            let dark = max(0, 128 - Self.luma(img, Vec2(x, axisY + o)))
            weight += dark
            moment += dark * (o + 0.5)
            maxDark = max(maxDark, dark)
            o += 1
        }
        return (weight > 0 ? moment / weight : 0, maxDark)
    }

    @Test func shadowTipCoincidesWithTipAtContact() {
        let scene = SceneRenderer.render(Self.shadowSpec(height: 0, k: 1.5))
        #expect(scene.penTouching)
        #expect(scene.trueTipShadow == scene.trueTip)
        // The shadow hides under the pen: nothing visible beyond the body edge.
        let profile = Self.shadowCentroid(scene.image, along: 484, axisY: 360)
        #expect(profile.maxDark < 3)
    }

    @Test(arguments: [1.5, 2.0])
    func shadowTipOffsetIsHeightTimesK(k: Double) {
        let spec = Self.shadowSpec(height: 10, k: k)
        let scene = SceneRenderer.render(spec)
        #expect(!scene.penTouching)
        let tip = scene.trueTip! * Self.size
        let shadow = scene.trueTipShadow! * Self.size
        #expect(abs(shadow.distance(to: tip) - 10 * k) <= 1)
        #expect(abs(shadow.x - tip.x) < 1e-6)
        // Image evidence: the visible shadow is centered 10·k px off the pen axis (±1 px).
        let profile = Self.shadowCentroid(scene.image, along: 484, axisY: tip.y)
        #expect(abs(profile.offset - 10 * k) <= 1, "measured \(profile.offset)")
        #expect(profile.maxDark > 20)
    }

    @Test func liftedPenShadowSeparatesFromTip() {
        // Default light/pen: the gap between tip and its shadow grows with height.
        let low = SceneRenderer.render(Self.writingSpec(height: 2))
        let high = SceneRenderer.render(Self.writingSpec(height: 12))
        let gapLow = (low.trueTipShadow! - low.trueTip!) * Self.size
        let gapHigh = (high.trueTipShadow! - high.trueTip!) * Self.size
        #expect(abs(gapLow.length - 3) < 1e-6)
        #expect(abs(gapHigh.length - 18) < 1e-6)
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
        #expect(Double(onSkin) / 21 >= 0.9, "\(onSkin)/21 landmarks on skin for \(pose)")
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
        #expect(Double(skin) / Double(total) < 0.01)
    }

    @Test func handScaleIsWristToMiddleTip() {
        let lm = SyntheticHand.pixelLandmarks(
            pose: .openPalm, anchor: Vec2(0.5, 0.9), rotation: 0.4, scale: 300, imageSize: Self.size)
        #expect(abs(lm[.wrist]!.distance(to: lm[.middleTip]!) - 300) < 1e-6)
        #expect(lm[.wrist]!.distance(to: Vec2(480, 648)) < 1e-9)
        // Rotation 0 points the fingers up (away from the user); the thumb is on the left of a right hand.
        let up = SyntheticHand.localLandmarks(.openPalm)
        #expect(up[.middleTip]!.y < -0.9)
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
        #expect(((thumb + index) / 2).distance(to: grip) < 0.04 * 340)
        // Opposite sides of the pen axis.
        let sideThumb = pen.axis.cross(thumb - grip)
        let sideIndex = pen.axis.cross(index - grip)
        #expect(sideThumb * sideIndex < 0)
        // The pen leaves the hand toward the tip: tip is farther from the wrist than the pinch.
        let tip = pen.tipPixel(imageSize: Self.size)
        #expect(tip.distance(to: lm[.wrist]!) > grip.distance(to: lm[.wrist]!))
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
        for (a, b) in zip(frames, frames.dropFirst()) {
            #expect(b.timestamp > a.timestamp)
            #expect(abs(b.timestamp - a.timestamp - 1.0 / 30) < 1e-9)
        }
        #expect(!frames.first!.penTouching && !frames.last!.penTouching)
        var strokesSeen = Set<Int>()
        var liftsBetween = 0
        var previousStroke: Int?
        for f in frames {
            let pen = f.spec.pen!
            if let k = f.strokeIndex {
                #expect(f.penTouching && pen.height == 0)
                strokesSeen.insert(k)
                previousStroke = k
            } else {
                #expect(!f.penTouching && pen.height > 0)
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

    @Test func writingScenarioTipFollowsStrokes() {
        let frames = Scenarios.writingStrokes(strokes: Self.letterL, fps: 30, liftHeightMM: 8, seed: 5)
        let size = Self.size
        for f in frames {
            guard let k = f.strokeIndex else { continue }
            let tip = f.spec.pen!.tip * size
            let a = Self.letterL[k][0] * size
            let b = Self.letterL[k][1] * size
            let t = max(0, min(1, (tip - a).dot(b - a) / (b - a).lengthSquared))
            #expect(tip.distance(to: a + (b - a) * t) < 1e-6)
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
        #expect((first.hands[0].point(.indexTip)! - from).length * 960 < 0.5)
        #expect((last.hands[0].point(.indexTip)! - to).length * 960 < 0.5)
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
        let spreads = frames.map { f -> Double in
            let h = SyntheticHand.observation(f.spec.hands[0], imageSize: Self.size)
            let i = h.point(.indexTip)! * Self.size
            let m = h.point(.middleTip)! * Self.size
            #expect(((i + m) / 2).distance(to: center * Self.size) < 0.5)
            return i.distance(to: m)
        }
        #expect(zip(spreads, spreads.dropFirst()).allSatisfy { $0 < $1 + 1e-9 })
        #expect(abs(spreads.first! - 0.15 * Scenarios.handScale) < 2)
        #expect(abs(spreads.last! - 0.45 * Scenarios.handScale) < 2)
    }

    // MARK: - Performance

    @Test func rendersFullFrameWellUnderBudget() {
        let spec = Self.writingSpec()
        var best = Duration.seconds(10)
        for _ in 0..<3 {
            let start = ContinuousClock.now
            _ = SceneRenderer.render(spec)
            best = min(best, ContinuousClock.now - start)
        }
        // Issue budget: < 100 ms at 960×720 in a debug build.
        #expect(best < .milliseconds(100), "render took \(best)")
    }
}
