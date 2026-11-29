import Foundation
import Testing

@testable import DeskNotesCore

// MARK: - Test fixtures

/// Deterministic splitmix64 generator for seeded noise.
private struct GestureRNG {
    var state: UInt64
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
    mutating func uniform() -> Double { Double(next() >> 11) / Double(1 << 53) }
    mutating func uniform(_ lo: Double, _ hi: Double) -> Double { lo + (hi - lo) * uniform() }
    mutating func gaussian() -> Double {
        let u1 = max(uniform(), 1e-12)
        let u2 = uniform()
        return (-2 * log(u1)).squareRoot() * cos(2 * Double.pi * u2)
    }
}

private enum Fixture {
    static let width = 960
    static let height = 720
    static let size = Vec2(Double(width), Double(height))
    static let image = BGRAImage(
        width: width, height: height, pixels: [UInt8](repeating: 0, count: width * height * 4))
    static let luma = LumaImage(width: width, height: height)

    static func frame(_ hands: [HandObservation], t: TimeInterval) -> FrameInput {
        FrameInput(timestamp: t, image: image, luma: luma, hands: hands)
    }

    /// Hand whose only meaningful joints are a wrist and the given fingertips (pixel space).
    static func pointer(tips: [Finger: Vec2], wrist: Vec2? = nil) -> HandObservation {
        var joints: [HandJoint: JointPoint] = [:]
        let w = wrist ?? (tips.values.first! + Vec2(0, 150))
        joints[.wrist] = JointPoint(location: w / size, confidence: 1)
        for (finger, p) in tips { joints[finger.tip] = JointPoint(location: p / size, confidence: 1) }
        return HandObservation(joints: joints)
    }
}

/// Procedural 3D hand: a palm-down skeleton with per-finger flexion, rolled/pitched, then orthographically
/// projected top-down (like the Desk View), rotated in-plane, scaled to a target palm size and noised.
private struct SyntheticHand {
    enum Pose: CaseIterable { case pointOne, pointTwo, penGrip, openPalm, flatHand, fist }

    /// Flexion (MCP, PIP, DIP) in radians and in-palm splay angle per finger.
    var flex: [Finger: (Double, Double, Double)] = [:]
    var splay: [Finger: Double] = [:]
    /// Thumb tip in hand units (lateral s, forward f, up u); nil = place at the index tip (pen grip).
    var thumbTip: SIMD3<Double>? = nil
    var pinchOffset = SIMD3<Double>(0.1, 0, 0.04)
    var roll = 0.0
    var pitch = 0.0

    // Hand units: wrist at the origin, s lateral (thumb side negative for a right hand), f forward, u up.
    static let mcp: [Finger: SIMD3<Double>] = [
        .index: [-0.3, 0.95, 0], .middle: [-0.1, 1.0, 0], .ring: [0.1, 0.95, 0], .little: [0.3, 0.85, 0],
    ]
    static let phalanges: [Finger: (Double, Double, Double)] = [
        .index: (0.42, 0.25, 0.19), .middle: (0.47, 0.29, 0.2), .ring: (0.44, 0.27, 0.2), .little: (0.34, 0.2, 0.17),
    ]
    static let thumbCMC = SIMD3<Double>(-0.28, 0.22, -0.05)
    static let longFingers: [Finger] = [.index, .middle, .ring, .little]

    static func make(_ pose: Pose, rng: inout GestureRNG) -> SyntheticHand {
        var h = SyntheticHand()
        func straight() -> (Double, Double, Double) {
            (rng.uniform(-0.05, 0.2), rng.uniform(0, 0.2), rng.uniform(0, 0.15))
        }
        func curled() -> (Double, Double, Double) {
            (rng.uniform(1.2, 1.6), rng.uniform(1.4, 1.9), rng.uniform(0.7, 1.2))
        }
        for f in longFingers { h.splay[f] = rng.uniform(-0.08, 0.08) }
        h.roll = rng.uniform(-0.35, 0.35)
        h.pitch = rng.uniform(0, 0.35)
        switch pose {
        case .pointOne:
            h.flex = [.index: straight(), .middle: curled(), .ring: curled(), .little: curled()]
            h.thumbTip = [rng.uniform(-0.15, 0.05), rng.uniform(0.75, 0.95), 0.12]
        case .pointTwo:
            h.flex = [.index: straight(), .middle: straight(), .ring: curled(), .little: curled()]
            h.splay[.index] = rng.uniform(-0.3, -0.1)
            h.splay[.middle] = rng.uniform(0.05, 0.25)
            h.thumbTip = [rng.uniform(0.0, 0.15), rng.uniform(0.75, 0.9), 0.12]
        case .penGrip:
            h.flex = [
                .index: (rng.uniform(0.3, 0.6), rng.uniform(0.5, 0.9), rng.uniform(0.2, 0.5)),
                .middle: (rng.uniform(0.5, 0.8), rng.uniform(0.9, 1.2), rng.uniform(0.4, 0.7)),
                .ring: curled(), .little: curled(),
            ]
            h.thumbTip = nil
            h.pinchOffset = [rng.uniform(-0.18, 0.18), rng.uniform(-0.18, 0.05), 0.05]
            // Writing hands rest on their little-finger side.
            h.roll = rng.uniform(0.3, 1.0)
            h.pitch = rng.uniform(0.1, 0.5)
        case .openPalm:
            h.flex = [.index: straight(), .middle: straight(), .ring: straight(), .little: straight()]
            h.splay = [.index: -0.25, .middle: -0.05, .ring: 0.1, .little: 0.3]
            h.thumbTip = [rng.uniform(-0.95, -0.75), rng.uniform(0.45, 0.7), 0]
        case .flatHand:
            // Fingers extended and held together: from above the tips converge slightly (no V, no leader).
            h.flex = [.index: straight(), .middle: straight(), .ring: straight(), .little: straight()]
            h.splay = [.index: 0.06, .middle: 0.0, .ring: -0.04, .little: -0.1]
            h.thumbTip = [rng.uniform(-0.6, -0.45), rng.uniform(0.5, 0.65), 0]
        case .fist:
            h.flex = [.index: curled(), .middle: curled(), .ring: curled(), .little: curled()]
            h.thumbTip = [rng.uniform(-0.15, 0.05), rng.uniform(0.75, 0.95), 0.18]
        }
        return h
    }

    static func expected(_ pose: Pose) -> HandRole {
        switch pose {
        case .pointOne: .pointing(fingers: [.index])
        // A spread open hand counts as two fingers: on real Desk View frames users zoom by spreading the whole hand.
        case .pointTwo, .openPalm: .pointing(fingers: [.index, .middle])
        case .penGrip: .penGrip
        case .flatHand, .fist: .idle
        }
    }

    /// 3D joints in hand units (before roll/pitch).
    func joints3D() -> [HandJoint: SIMD3<Double>] {
        var out: [HandJoint: SIMD3<Double>] = [.wrist: .zero]
        for f in Self.longFingers {
            let (a, b, c) = flex[f] ?? (0, 0, 0)
            let (l1, l2, l3) = Self.phalanges[f]!
            let sp = splay[f] ?? 0
            var p = Self.mcp[f]!
            out[f.joints[0]] = p
            var phi = 0.0
            for (k, (bend, len)) in [(a, l1), (b, l2), (c, l3)].enumerated() {
                phi += bend
                let dir = SIMD3<Double>(sin(sp) * cos(phi), cos(sp) * cos(phi), -sin(phi))
                p += dir * len
                out[f.joints[k + 1]] = p
            }
        }
        let tip = thumbTip ?? (out[.indexTip]! + pinchOffset)
        let cmc = Self.thumbCMC
        let axis = tip - cmc
        let bow = SIMD3<Double>(-axis.y, axis.x, 0) * (axis.x <= 0 ? 0.12 : -0.12)
        out[.thumbCMC] = cmc
        out[.thumbMP] = cmc + axis * 0.42 + bow
        out[.thumbIP] = cmc + axis * 0.72 + bow * 0.6
        out[.thumbTip] = tip
        return out
    }

    /// Projected observation in image space.
    func observation(
        rotation: Double, palmPixels: Double, center: Vec2, chirality: Chirality, noiseSigma: Double,
        rng: inout GestureRNG
    ) -> HandObservation {
        let mirror = chirality == .left ? -1.0 : 1.0
        var projected: [HandJoint: Vec2] = [:]
        let joints3D = joints3D()
        for joint in HandJoint.allCases {
            let q = joints3D[joint]!
            var v = SIMD3<Double>(q.x * mirror, q.y, q.z)
            // Roll about the forward axis, then pitch about the lateral axis (fingers dip toward the desk).
            let (cr, sr) = (cos(roll * mirror), sin(roll * mirror))
            v = SIMD3(v.x * cr - v.z * sr, v.y, v.x * sr + v.z * cr)
            let (cp, spch) = (cos(pitch), sin(pitch))
            v = SIMD3(v.x, v.y * cp + v.z * spch, -v.y * spch + v.z * cp)
            // Top-down orthographic projection; forward points up the image (away from the user) at rotation 0.
            projected[joint] = Vec2(v.x, -v.y)
        }
        let palmUnits =
            (projected[.wrist]!.distance(to: projected[.indexMCP]!)
                + projected[.wrist]!.distance(to: projected[.littleMCP]!)
                + projected[.indexMCP]!.distance(to: projected[.littleMCP]!)) / 3
        let k = palmPixels / palmUnits
        let (c, s) = (cos(rotation), sin(rotation))
        var joints: [HandJoint: JointPoint] = [:]
        // Iterate in a fixed order so the seeded noise is reproducible.
        for joint in HandJoint.allCases {
            let p = projected[joint]!
            let r = Vec2(p.x * c - p.y * s, p.x * s + p.y * c) * k
            let noisy = center + r + Vec2(rng.gaussian(), rng.gaussian()) * noiseSigma
            joints[joint] = JointPoint(location: noisy / Fixture.size, confidence: 0.9)
        }
        return HandObservation(chirality: chirality, joints: joints)
    }
}

// MARK: - HandMetrics

@Suite struct HandMetricsTests {
    @Test func palmSizeMatchesDefinitionAndToleratesMissingJoints() throws {
        let w = Vec2(480, 600), i = Vec2(450, 500), l = Vec2(540, 510)
        var hand = HandObservation(joints: [
            .wrist: JointPoint(location: w / Fixture.size, confidence: 1),
            .indexMCP: JointPoint(location: i / Fixture.size, confidence: 1),
            .littleMCP: JointPoint(location: l / Fixture.size, confidence: 1),
        ])
        let expected = (w.distance(to: i) + w.distance(to: l) + i.distance(to: l)) / 3
        let palm = try #require(HandMetrics.palmSize(hand, imageSize: Fixture.size))
        #expect(abs(palm - expected) < 1e-9)

        hand.joints[.wrist] = nil
        let partial = try #require(HandMetrics.palmSize(hand, imageSize: Fixture.size))
        #expect(abs(partial - i.distance(to: l)) < 1e-9)

        hand.joints[.indexMCP] = nil
        #expect(HandMetrics.palmSize(hand, imageSize: Fixture.size) == nil)
    }

    @Test func extensionSeparatesStraightAndCurledFingers() throws {
        var rng = GestureRNG(state: 7)
        for rotation in stride(from: 0.0, to: 2 * Double.pi, by: Double.pi / 6) {
            var h = SyntheticHand.make(.pointOne, rng: &rng)
            h.roll = 0
            h.pitch = 0
            h.flex[.index] = (0, 0, 0)
            let obs = h.observation(
                rotation: rotation, palmPixels: 120, center: Vec2(480, 360), chirality: .right, noiseSigma: 0,
                rng: &rng)
            let index = try #require(HandMetrics.extension(of: .index, in: obs, imageSize: Fixture.size))
            let middle = try #require(HandMetrics.extension(of: .middle, in: obs, imageSize: Fixture.size))
            #expect(index > 0.95)
            #expect(middle < 0.2)
        }
    }

    @Test func extensionIsNilWithoutTip() {
        var rng = GestureRNG(state: 1)
        var obs = SyntheticHand.make(.pointOne, rng: &rng).observation(
            rotation: 0, palmPixels: 100, center: Vec2(480, 360), chirality: .right, noiseSigma: 0, rng: &rng)
        obs.joints[.indexTip]?.confidence = 0.1
        #expect(HandMetrics.extension(of: .index, in: obs, imageSize: Fixture.size) == nil)
    }

    @Test func pinchRatioIsHandRelative() throws {
        var rng = GestureRNG(state: 3)
        let hand = SyntheticHand.make(.penGrip, rng: &rng)
        var ratios: [Double] = []
        for palm in [60.0, 200.0] {
            var quiet = GestureRNG(state: 3)
            let obs = hand.observation(
                rotation: 1, palmPixels: palm, center: Vec2(480, 360), chirality: .right, noiseSigma: 0, rng: &quiet)
            ratios.append(try #require(HandMetrics.pinchRatio(obs, imageSize: Fixture.size)))
        }
        #expect(abs(ratios[0] - ratios[1]) < 1e-9)
        #expect(ratios[0] < 0.4)
    }
}

// MARK: - HandRoleClassifier

@Suite struct HandRoleClassifierTests {
    /// Landmark noise levels: both in release builds, only the stronger one in debug builds (the CI gate; every frame
    /// runs the image pen-evidence scan, about 45 s per level).
    static let noiseFractions: [Double] = {
        #if DEBUG
            return [0.05]
        #else
            return [0.025, 0.05]
        #endif
    }()

    /// Every pose × rotation 0…330° × palm 60–200 px × both hands, 15 noisy frames per sequence.
    /// Landmark noise σ = `noiseFraction` × palm size (min 1 px), independently per joint and frame.
    @Test(arguments: Self.noiseFractions)
    func classificationAccuracyUnderRotationAndScale(noiseFraction: Double) {
        var rng = GestureRNG(state: 2024)
        let framesPerSequence = 15
        let settle = HandRoleClassifier.Parameters().framesToSwitch - 1
        var correct: [SyntheticHand.Pose: Int] = [:]
        var total: [SyntheticHand.Pose: Int] = [:]
        var rawCorrect = 0
        var rawTotal = 0
        for pose in SyntheticHand.Pose.allCases {
            for rotationDeg in stride(from: 0.0, to: 360.0, by: 30.0) {
                for palm in [60.0, 90.0, 130.0, 200.0] {
                    for chirality in [Chirality.right, .left] {
                        let hand = SyntheticHand.make(pose, rng: &rng)
                        let expected = SyntheticHand.expected(pose)
                        var classifier = HandRoleClassifier()
                        let sigma = max(1.0, noiseFraction * palm)
                        let center = Vec2(rng.uniform(300, 660), rng.uniform(250, 470))
                        for i in 0..<framesPerSequence {
                            let obs = hand.observation(
                                rotation: rotationDeg * Double.pi / 180, palmPixels: palm,
                                center: center + Vec2(Double(i), 0), chirality: chirality, noiseSigma: sigma,
                                rng: &rng)
                            let roles = classifier.classify(Fixture.frame([obs], t: Double(i) / 30))
                            rawTotal += 1
                            if classifier.instantaneousRole(obs, imageSize: Fixture.size) == expected {
                                rawCorrect += 1
                            }
                            guard i >= settle else { continue }
                            total[pose, default: 0] += 1
                            if roles == [expected] { correct[pose, default: 0] += 1 }
                        }
                    }
                }
            }
        }
        let allCorrect = correct.values.reduce(0, +)
        let allTotal = total.values.reduce(0, +)
        let overall = Double(allCorrect) / Double(allTotal)
        for pose in SyntheticHand.Pose.allCases {
            let acc = Double(correct[pose, default: 0]) / Double(total[pose, default: 1])
            print("HandRole accuracy noise=\(noiseFraction) \(pose): \(String(format: "%.4f", acc))")
            #expect(acc >= 0.95, "accuracy for \(pose) = \(acc)")
        }
        print(
            "HandRole accuracy noise=\(noiseFraction) overall (after hysteresis): \(String(format: "%.4f", overall)); "
                + "raw per-frame: \(String(format: "%.4f", Double(rawCorrect) / Double(rawTotal)))")
        #expect(overall >= 0.95)
    }

    @Test func hysteresisRequiresConsecutiveFrames() {
        var rng = GestureRNG(state: 11)
        let point = SyntheticHand.make(.pointOne, rng: &rng).observation(
            rotation: 0, palmPixels: 120, center: Vec2(480, 400), chirality: .right, noiseSigma: 0, rng: &rng)
        let fist = SyntheticHand.make(.fist, rng: &rng).observation(
            rotation: 0, palmPixels: 120, center: Vec2(480, 400), chirality: .right, noiseSigma: 0, rng: &rng)
        var c = HandRoleClassifier()
        var t = 0.0
        func step(_ h: HandObservation) -> HandRole {
            t += 1.0 / 30
            return c.classify(Fixture.frame([h], t: t))[0]
        }
        #expect(step(point) == .idle)
        #expect(step(point) == .idle)
        #expect(step(point) == .pointing(fingers: [.index]))
        // A single (or double) contradicting frame does not switch the role.
        #expect(step(fist) == .pointing(fingers: [.index]))
        #expect(step(fist) == .pointing(fingers: [.index]))
        #expect(step(point) == .pointing(fingers: [.index]))
        #expect(step(fist) == .pointing(fingers: [.index]))
        #expect(step(fist) == .pointing(fingers: [.index]))
        #expect(step(fist) == .idle)
    }

    @Test func penGripSurvivesDetectionDropout() {
        var rng = GestureRNG(state: 21)
        let grip = SyntheticHand.make(.penGrip, rng: &rng)
        var c = HandRoleClassifier()
        var roles: [[HandRole]] = []
        // Grip, 1 frame without a hand, grip; then a 5-frame dropout (the default `maxMissedFrames`), grip.
        let present = [true, true, false, true, true, false, false, false, false, false, true, true]
        for (i, visible) in present.enumerated() {
            let obs = grip.observation(
                rotation: 0.4, palmPixels: 110, center: Vec2(500 + Double(i), 450), chirality: .right,
                noiseSigma: 1, rng: &rng)
            roles.append(c.classify(Fixture.frame(visible ? [obs] : [], t: Double(i) / 30)))
        }
        for (i, visible) in present.enumerated() where visible {
            #expect(roles[i] == [.penGrip], "frame \(i)")
        }
    }

    @Test func dropoutLongerThanMaxMissedFramesStartsFresh() {
        var rng = GestureRNG(state: 22)
        let point = SyntheticHand.make(.pointOne, rng: &rng).observation(
            rotation: 0, palmPixels: 120, center: Vec2(480, 400), chirality: .right, noiseSigma: 0, rng: &rng)
        var c = HandRoleClassifier()
        var i = 0
        func step(_ hands: [HandObservation]) -> [HandRole] {
            i += 1
            return c.classify(Fixture.frame(hands, t: Double(i) / 30))
        }
        for _ in 0..<4 { _ = step([point]) }
        for _ in 0..<5 { _ = step([]) }
        #expect(step([point]) == [.pointing(fingers: [.index])])
        for _ in 0..<6 { _ = step([]) }
        #expect(step([point]) == [.idle])
    }

    @Test func entersPenGripImmediatelyButLeavesWithHysteresis() {
        var rng = GestureRNG(state: 23)
        let point = SyntheticHand.make(.pointOne, rng: &rng).observation(
            rotation: 0, palmPixels: 120, center: Vec2(480, 400), chirality: .right, noiseSigma: 0, rng: &rng)
        let grip = SyntheticHand.make(.penGrip, rng: &rng).observation(
            rotation: 0, palmPixels: 120, center: Vec2(480, 400), chirality: .right, noiseSigma: 0, rng: &rng)
        var c = HandRoleClassifier()
        var i = 0
        func step(_ h: HandObservation) -> HandRole {
            i += 1
            return c.classify(Fixture.frame([h], t: Double(i) / 30))[0]
        }
        for _ in 0..<4 { _ = step(point) }
        #expect(step(point) == .pointing(fingers: [.index]))
        #expect(step(grip) == .penGrip)
        #expect(step(point) == .penGrip)
        #expect(step(point) == .penGrip)
        #expect(step(point) == .pointing(fingers: [.index]))
    }

    @Test func tracksTwoHandsIndependentlyAcrossReordering() {
        var rng = GestureRNG(state: 5)
        let left = SyntheticHand.make(.pointOne, rng: &rng).observation(
            rotation: 0.3, palmPixels: 100, center: Vec2(250, 450), chirality: .left, noiseSigma: 0, rng: &rng)
        let right = SyntheticHand.make(.penGrip, rng: &rng).observation(
            rotation: -0.3, palmPixels: 100, center: Vec2(700, 450), chirality: .right, noiseSigma: 0, rng: &rng)
        var c = HandRoleClassifier()
        var roles: [HandRole] = []
        for i in 0..<6 {
            let hands = i.isMultiple(of: 2) ? [left, right] : [right, left]
            roles = c.classify(Fixture.frame(hands, t: Double(i) / 30))
            if i.isMultiple(of: 2) == false { roles.reverse() }
        }
        #expect(roles == [.pointing(fingers: [.index]), .penGrip])
    }
}

// MARK: - GestureRecognizer

@Suite struct GestureRecognizerTests {
    static let quad = QuadDeskMapping(corners: [Vec2(0.2, 0.12), Vec2(0.82, 0.15), Vec2(0.88, 0.92), Vec2(0.12, 0.88)])!

    private static func sumPan(_ events: [NavigationEvent]) -> Vec2 {
        events.reduce(Vec2.zero) { acc, e in
            if case .pan(let d) = e { return acc + d }
            return acc
        }
    }

    private static func totalPanLength(_ events: [NavigationEvent]) -> Double {
        events.reduce(0) { acc, e in
            if case .pan(let d) = e { return acc + d.length }
            return acc
        }
    }

    private static func zoomProduct(_ events: [NavigationEvent]) -> Double {
        events.reduce(1) { acc, e in
            if case .zoom(let s, _) = e { return acc * s }
            return acc
        }
    }

    private static func allFinite(_ events: [NavigationEvent]) -> Bool {
        events.allSatisfy { e in
            switch e {
            case .pan(let d): d.x.isFinite && d.y.isFinite
            case .zoom(let s, let a): s.isFinite && a.x.isFinite && a.y.isFinite
            case .ended: true
            }
        }
    }

    /// Runs a one-finger pan of `distance` desk units along x; returns all events emitted after engagement.
    private func runPan(mapping: any DeskMapping, noise: Double, seed: UInt64) -> [NavigationEvent] {
        var rng = GestureRNG(state: seed)
        var g = GestureRecognizer()
        let start = Vec2(0.35, 0.5)
        var events: [NavigationEvent] = []
        var frame = 0
        func step(_ desk: Vec2) {
            let px = mapping.imagePoint(fromDesk: desk) * Fixture.size + Vec2(rng.gaussian(), rng.gaussian()) * noise
            let hand = Fixture.pointer(tips: [.index: px])
            events += g.update(
                Fixture.frame([hand], t: Double(frame) / 30), roles: [.pointing(fingers: [.index])], mapping: mapping)
            frame += 1
        }
        for _ in 0..<8 { step(start) }  // engagement while stationary
        for i in 1...30 { step(start + Vec2(0.3 * Double(i) / 30, 0)) }
        for _ in 0..<20 { step(start + Vec2(0.3, 0)) }
        return events
    }

    @Test func panSumsToFingerMotion() {
        for (name, mapping) in [("identity", IdentityDeskMapping() as any DeskMapping), ("quad", Self.quad)] {
            for noise in [0.0, 1.5] {
                let events = runPan(mapping: mapping, noise: noise, seed: 99)
                let sum = Self.sumPan(events)
                print("Pan \(name) noise \(noise): summed delta = \(sum) (target 0.3, 0)")
                #expect(abs(sum.x - 0.3) < 0.3 * 0.03)
                #expect(abs(sum.y) < 0.3 * 0.03)
                #expect(Self.allFinite(events))
                #expect(!events.contains { if case .zoom = $0 { true } else { false } })
            }
        }
    }

    @Test func panRequiresEngagementFrames() {
        var params = GestureRecognizer.Parameters()
        params.engageFrames = 4
        var g = GestureRecognizer(parameters: params)
        var emitted: [Int] = []
        for i in 0..<10 {
            let hand = Fixture.pointer(tips: [.index: Vec2(300 + Double(i) * 10, 400)])
            let ev = g.update(
                Fixture.frame([hand], t: Double(i) / 30), roles: [.pointing(fingers: [.index])],
                mapping: IdentityDeskMapping())
            if !ev.isEmpty { emitted.append(i) }
        }
        // Engages on the 4th frame (index 3); the first pan can only come after that.
        #expect(emitted.first == 4)
    }

    @Test func stationaryJitterProducesNegligiblePan() {
        for seed: UInt64 in [1, 2, 3, 4, 5] {
            var rng = GestureRNG(state: seed)
            var g = GestureRecognizer()
            var events: [NavigationEvent] = []
            for i in 0..<60 {
                let p = Vec2(480, 360) + Vec2(rng.gaussian(), rng.gaussian()) * 1.5
                events += g.update(
                    Fixture.frame([Fixture.pointer(tips: [.index: p])], t: Double(i) / 30),
                    roles: [.pointing(fingers: [.index])], mapping: IdentityDeskMapping())
            }
            let total = Self.totalPanLength(events)
            print("Jitter seed \(seed): total |pan| = \(total)")
            #expect(total < 0.005)
        }
    }

    private func runPinch(twoHands: Bool, from d0: Double, to d1: Double) -> [NavigationEvent] {
        var g = GestureRecognizer()
        let center = Vec2(480, 380)
        var events: [NavigationEvent] = []
        var frame = 0
        func step(_ d: Double) {
            let a = center - Vec2(d / 2, 0), b = center + Vec2(d / 2, 0)
            let hands: [HandObservation]
            let roles: [HandRole]
            if twoHands {
                hands = [Fixture.pointer(tips: [.index: a]), Fixture.pointer(tips: [.index: b])]
                roles = [.pointing(fingers: [.index]), .pointing(fingers: [.index])]
            } else {
                hands = [Fixture.pointer(tips: [.index: a, .middle: b], wrist: center + Vec2(0, 160))]
                roles = [.pointing(fingers: [.index, .middle])]
            }
            events += g.update(Fixture.frame(hands, t: Double(frame) / 30), roles: roles, mapping: Self.quad)
            frame += 1
        }
        for _ in 0..<8 { step(d0) }
        for i in 1...30 { step(d0 + (d1 - d0) * Double(i) / 30) }
        for _ in 0..<20 { step(d1) }
        return events
    }

    @Test func pinchSpreadDoublesZoom() {
        for (twoHands, d0) in [(true, 150.0), (false, 80.0)] {
            let events = runPinch(twoHands: twoHands, from: d0, to: 2 * d0)
            let product = Self.zoomProduct(events)
            let pan = Self.totalPanLength(events)
            print("Pinch twoHands=\(twoHands) \(d0)→\(2 * d0) px: zoom product = \(product), total |pan| = \(pan)")
            #expect(abs(product - 2) < 2 * 0.03)
            #expect(pan < 0.005)  // midpoint is stationary
            #expect(Self.allFinite(events))
        }
        let shrink = Self.zoomProduct(runPinch(twoHands: true, from: 300, to: 150))
        #expect(abs(shrink - 0.5) < 0.5 * 0.03)
    }

    @Test func zoomAnchorIsMidpointInDeskSpace() throws {
        let events = runPinch(twoHands: true, from: 150, to: 300)
        let expected = Self.quad.deskPoint(fromImage: Vec2(480, 380) / Fixture.size)
        let anchors = events.compactMap { e -> Vec2? in
            if case .zoom(_, let a) = e { return a }
            return nil
        }
        #expect(!anchors.isEmpty)
        for a in anchors { #expect(a.distance(to: expected) < 1e-3) }
    }

    @Test func scaleIsClampedAndNeverNaN() {
        var g = GestureRecognizer()
        let center = Vec2(480, 360)
        var events: [NavigationEvent] = []
        let distances: [Double] = Array(repeating: 40, count: 6) + [400, 400, 0, 0, 0, 40, 1e-9, 400]
        for (i, d) in distances.enumerated() {
            let hands = [
                Fixture.pointer(tips: [.index: center - Vec2(d / 2, 0)]),
                Fixture.pointer(tips: [.index: center + Vec2(d / 2, 0)]),
            ]
            events += g.update(
                Fixture.frame(hands, t: Double(i) / 30),
                roles: [.pointing(fingers: [.index]), .pointing(fingers: [.index])],
                mapping: IdentityDeskMapping())
        }
        #expect(Self.allFinite(events))
        for e in events {
            if case .zoom(let s, _) = e { #expect(s >= 0.8 && s <= 1.25) }
        }
    }

    @Test func penGripSuppressesAllNavigation() {
        var g = GestureRecognizer()
        var events: [NavigationEvent] = []
        for i in 0..<60 {
            let finger = Fixture.pointer(tips: [.index: Vec2(200 + Double(i) * 6, 400)])
            let other = Fixture.pointer(tips: [.index: Vec2(700, 400 - Double(i) * 3)])
            events += g.update(
                Fixture.frame([finger, other], t: Double(i) / 30), roles: [.pointing(fingers: [.index]), .penGrip],
                mapping: IdentityDeskMapping())
        }
        #expect(events.isEmpty)
    }

    @Test func penGripAppearingEndsActiveGesture() {
        var g = GestureRecognizer()
        var events: [NavigationEvent] = []
        for i in 0..<40 {
            let finger = Fixture.pointer(tips: [.index: Vec2(200 + Double(i) * 6, 400)])
            let pen = Fixture.pointer(tips: [.index: Vec2(700, 400)])
            let roles: [HandRole] =
                i < 20 ? [.pointing(fingers: [.index]), .idle] : [.pointing(fingers: [.index]), .penGrip]
            let ev = g.update(
                Fixture.frame([finger, pen], t: Double(i) / 30), roles: roles, mapping: IdentityDeskMapping())
            if i >= 20 { events += ev }
        }
        #expect(events == [.ended])
    }

    @Test func endsOnceWhenFingerLifts() {
        var g = GestureRecognizer()
        var ended = 0
        var lastPanFrame = -1
        for i in 0..<40 {
            let lifted = i >= 20
            let hands = lifted ? [] : [Fixture.pointer(tips: [.index: Vec2(300 + Double(i) * 5, 400)])]
            let roles: [HandRole] = lifted ? [] : [.pointing(fingers: [.index])]
            for e in g.update(Fixture.frame(hands, t: Double(i) / 30), roles: roles, mapping: IdentityDeskMapping()) {
                if e == .ended { ended += 1 } else { lastPanFrame = i }
            }
        }
        #expect(ended == 1)
        #expect(lastPanFrame < 20)
    }

    @Test func switchingOneToTwoFingersDoesNotJump() {
        var g = GestureRecognizer()
        var events: [NavigationEvent] = []
        let tipA = Vec2(400, 400), tipB = Vec2(520, 380)
        for i in 0..<50 {
            let hand: HandObservation
            let role: HandRole
            switch i {
            case 0..<15, 35...:
                hand = Fixture.pointer(tips: [.index: tipA], wrist: Vec2(450, 560))
                role = .pointing(fingers: [.index])
            default:
                hand = Fixture.pointer(tips: [.index: tipA, .middle: tipB], wrist: Vec2(450, 560))
                role = .pointing(fingers: [.index, .middle])
            }
            events += g.update(Fixture.frame([hand], t: Double(i) / 30), roles: [role], mapping: IdentityDeskMapping())
        }
        // Control point jumps from a single tip to the midpoint and back; neither switch may produce motion.
        #expect(!events.contains(.ended))
        #expect(Self.totalPanLength(events) < 0.002)
        #expect(abs(Self.zoomProduct(events) - 1) < 1e-9)
    }

    @Test func sourceHandChangeDoesNotJump() {
        var g = GestureRecognizer()
        var events: [NavigationEvent] = []
        for i in 0..<40 {
            // Hand A points and drifts right; on frame 20 it stops pointing and hand B starts far away.
            let a = Fixture.pointer(tips: [.index: Vec2(200 + Double(min(i, 19)) * 2, 400)])
            let b = Fixture.pointer(tips: [.index: Vec2(700, 300 - Double(max(i - 20, 0)) * 2)])
            let roles: [HandRole] =
                i < 20 ? [.pointing(fingers: [.index]), .idle] : [.idle, .pointing(fingers: [.index])]
            events += g.update(Fixture.frame([a, b], t: Double(i) / 30), roles: roles, mapping: IdentityDeskMapping())
        }
        let largest = events.reduce(0.0) { acc, e in
            if case .pan(let d) = e { return max(acc, d.length) }
            return acc
        }
        let total = Self.totalPanLength(events)
        // Real motion: A 38 px along x, B 38 px along y (minus leash lag); the 500 px source jump is never emitted.
        let realMotion = 76.0 / 720
        #expect(largest < 0.01)
        #expect(total < realMotion)
        #expect(!events.contains(.ended))
    }

    @Test func pointingHandGrabbingPenStopsPanningImmediately() {
        var rng = GestureRNG(state: 31)
        let point = SyntheticHand.make(.pointOne, rng: &rng)
        let grip = SyntheticHand.make(.penGrip, rng: &rng)
        var classifier = HandRoleClassifier()
        var recognizer = GestureRecognizer()
        var afterGrip: [NavigationEvent] = []
        var beforeGrip: [NavigationEvent] = []
        for i in 0..<40 {
            let pose = i < 20 ? point : grip
            let obs = pose.observation(
                rotation: 0.1, palmPixels: 110, center: Vec2(300 + Double(i) * 6, 500), chirality: .right,
                noiseSigma: 1, rng: &rng)
            let frame = Fixture.frame([obs], t: Double(i) / 30)
            let events = recognizer.update(frame, roles: classifier.classify(frame), mapping: IdentityDeskMapping())
            if i < 20 { beforeGrip += events } else { afterGrip += events }
        }
        #expect(Self.totalPanLength(beforeGrip) > 0.05)
        #expect(afterGrip == [.ended])
    }

    @Test func classifierAndRecognizerEndToEnd() {
        var rng = GestureRNG(state: 77)
        var hand = SyntheticHand.make(.pointOne, rng: &rng)
        hand.roll = 0.1
        var classifier = HandRoleClassifier()
        var recognizer = GestureRecognizer()
        var events: [NavigationEvent] = []
        for i in 0..<60 {
            let x = 300 + Double(min(max(i - 10, 0), 30)) * 6  // 180 px move after settling
            let obs = hand.observation(
                rotation: 0.2, palmPixels: 110, center: Vec2(x, 520), chirality: .right, noiseSigma: 1.0, rng: &rng)
            let frame = Fixture.frame([obs], t: Double(i) / 30)
            let roles = classifier.classify(frame)
            events += recognizer.update(frame, roles: roles, mapping: IdentityDeskMapping())
        }
        let sum = Self.sumPan(events)
        print("End-to-end pan: \(sum) (target \(180.0 / 960), 0)")
        #expect(abs(sum.x - 180.0 / 960) < 0.01)
        #expect(abs(sum.y) < 0.01)
    }
}
