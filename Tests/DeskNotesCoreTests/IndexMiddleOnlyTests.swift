import DeskNotesTestSupport
import Foundation
import Testing

@testable import DeskNotesCore

/// Pan and zoom use the index and middle fingers only: whatever thumb, ring and little joints do, the navigation output
/// is identical as long as each hand gets the same pen-grip decision.
@Suite struct IndexMiddleOnlyTests {
    private static let size = Vec2(480, 360)
    private static let image = BGRAImage(width: 480, height: 360, pixels: [UInt8](repeating: 0, count: 480 * 360 * 4))
    private static let luma = LumaImage(width: 480, height: 360)
    /// A desk region whose edges the scripted hands cross.
    private static let desk = QuadDeskMapping(
        corners: [Vec2(0.2, 0.02), Vec2(0.9, 0.03), Vec2(0.92, 0.65), Vec2(0.18, 0.62)])!
    private static let otherJoints: [HandJoint] = [Finger.thumb, .ring, .little].flatMap(\.joints)

    private enum Change: CaseIterable { case drop, randomize, move, mixed }

    /// `hands` with every thumb, ring and little joint dropped, put anywhere or moved.
    private static func altered(
        _ hands: [HandObservation], _ change: Change, rng: inout SeededRandom
    ) -> [HandObservation] {
        hands.map { hand in
            var out = hand
            for joint in otherJoints {
                let pick = rng.nextUnit()
                let x = -0.2 + 1.4 * rng.nextUnit()
                let y = -0.2 + 1.4 * rng.nextUnit()
                let confidence = Float(rng.nextUnit())
                let shift = Vec2(rng.nextGaussian(), rng.nextGaussian()) * 0.15
                let kind: Change =
                    change == .mixed ? (pick < 0.33 ? .drop : pick < 0.66 ? .randomize : .move) : change
                switch kind {
                case .drop: out.joints[joint] = nil
                case .randomize, .mixed:
                    out.joints[joint] = JointPoint(location: Vec2(x, y), confidence: confidence)
                case .move:
                    guard let p = hand.joints[joint] else { continue }
                    out.joints[joint] = JointPoint(location: p.location + shift, confidence: p.confidence)
                }
            }
            return out
        }
    }

    /// 45 frames of one or two moving hands that point, spread and flatten, with dropped joints and lost hands.
    private static func scene(seed: UInt64) -> [[HandObservation]] {
        var rng = SeededRandom(seed: seed)
        var noise = SeededRandom(seed: seed &+ 1_000_000)
        let hands = rng.nextUnit() < 0.25 ? 2 : 1
        var knuckles: [Vec2] = []
        var steps: [Vec2] = []
        for h in 0..<hands {
            knuckles.append(Vec2(180 + 130 * Double(h) + 60 * rng.nextUnit(), 290 + 40 * rng.nextUnit()))
            steps.append(Vec2(6 * rng.nextUnit() - 3, 3 * rng.nextUnit() - 2))
        }
        var spreads = [Double](repeating: 0.4, count: hands)
        var poses: [DeskViewGesturePose] = (0..<hands).map { _ in .pointResting }
        let dropRate = 0.15 * rng.nextUnit()
        let rotation = 0.8 * rng.nextUnit() - 0.4
        var out: [[HandObservation]] = []
        for frame in 0..<45 {
            var observed: [HandObservation] = []
            for h in 0..<hands {
                if frame % 12 == 0 {
                    let pick = rng.nextUnit()
                    spreads[h] = 0.3 + 0.35 * rng.nextUnit()
                    poses[h] = pick < 0.5 ? .pointResting : pick < 0.85 ? .spread(spreads[h]) : .flat
                } else if case .spread = poses[h] {
                    spreads[h] = min(spreads[h] + 0.02, 0.75)
                    poses[h] = .spread(spreads[h])
                }
                let hand = DeskViewGestureHand(
                    pose: poses[h], knuckles: knuckles[h] + steps[h] * Double(frame), knuckleWidth: 160,
                    rotation: rotation)
                var dropped = Set<HandJoint>()
                for joint in HandJoint.allCases where rng.nextUnit() < dropRate { dropped.insert(joint) }
                // Sometimes Vision loses the index and middle fingers altogether.
                if rng.nextUnit() < 0.05 { dropped.formUnion(Finger.index.joints + Finger.middle.joints) }
                let artifacts = DeskViewArtifacts(jitter: 0.015, dropped: dropped)
                let obs = hand.observation(imageSize: size, artifacts: artifacts, rng: &noise)
                if rng.nextUnit() >= 0.04 { observed.append(obs) }
            }
            out.append(observed)
        }
        return out
    }

    private static func frame(_ hands: [HandObservation], _ index: Int) -> FrameInput {
        FrameInput(timestamp: Double(index) / 30, image: image, luma: luma, hands: hands)
    }

    private struct NoTip: PenTipDetecting {
        mutating func detect(_ frame: FrameInput, handIndex: Int?) -> PenTipEstimate? { nil }
        mutating func reset() {}
    }

    private struct NoContact: ContactEstimating {
        mutating func update(_ frame: FrameInput, tip: PenTipEstimate?) -> ContactEstimate {
            ContactEstimate(probability: 0, isDown: false, signals: [:])
        }
        mutating func reset() {}
    }

    /// Pointing tracker and recognizer, the pen-grip decision given (random runs of pen grips), over 300 seeds: the
    /// altered hands navigate identically, also when the engine takes a pointing role from a hand without the tips it
    /// would be judged by (its desk-region check then falls back to every joint of the hand).
    @Test func navigationIgnoresTheOtherFingersForTheSamePenGrips() {
        var events = 0
        var zooms = 0
        var differing: [UInt64] = []
        for seed: UInt64 in 1...300 {
            let scene = Self.scene(seed: seed)
            var rng = SeededRandom(seed: seed &+ 2_000_000)
            var trackers = (0..<2).map { _ in PointingTracker(parameters: .init()) }
            var recognizers = (0..<2).map { _ in GestureRecognizer() }
            let change = Change.allCases[Int(seed) % Change.allCases.count]
            var gripUntil = -1
            var same = true
            for (i, hands) in scene.enumerated() {
                if i > gripUntil, rng.nextUnit() < 0.03 { gripUntil = i + Int(rng.nextUnit() * 6) }
                let grips = hands.indices.map { $0 == 0 && i <= gripUntil }
                let variants = [hands, Self.altered(hands, change, rng: &rng)]
                var outputs: [[NavigationEvent]] = []
                for v in 0..<2 {
                    var roles = trackers[v].update(variants[v], holdsPen: grips, imageSize: Self.size)
                    for h in roles.indices {
                        guard case .pointing(let fingers) = roles[h] else { continue }
                        let tipless = fingers.allSatisfy { variants[v][h].point($0.tip) == nil }
                        if v == 1, tipless, rng.nextUnit() < 0.5 { roles[h] = .idle }
                    }
                    outputs.append(
                        recognizers[v].update(Self.frame(variants[v], i), roles: roles, mapping: Self.desk))
                }
                if outputs[0] != outputs[1] { same = false }
                events += outputs[0].count
                zooms += outputs[0].filter { if case .zoom = $0 { true } else { false } }.count
            }
            if !same { differing.append(seed) }
        }
        print(
            "Index/middle only (given pen grips): 300 seeds, \(events) events, \(zooms) zooms, differing \(differing)")
        #expect(differing.isEmpty)
        #expect(events > 1000)
        #expect(zooms > 100)
    }

    /// The whole engine (roles with the pen-grip stage, desk region, recognizer): seeds whose hands get the same
    /// pen-grip decision on every frame navigate identically. Up to 600 seeds, until 200 of them compared (20 in debug
    /// builds, where the pen-grip image scan is slow).
    @Test func engineNavigationIgnoresTheOtherFingers() {
        #if DEBUG
            let wanted = 20
        #else
            let wanted = 200
        #endif
        var compared = 0
        var tried = 0
        var events = 0
        var differing: [UInt64] = []
        for seed: UInt64 in 10_001...10_600 where compared < wanted {
            tried += 1
            let scene = Self.scene(seed: seed)
            var rng = SeededRandom(seed: seed &+ 2_000_000)
            var engines = (0..<2).map { _ in
                TrackingEngine(
                    roles: HandRoleClassifier(), tip: NoTip(), contact: NoContact(), gestures: GestureRecognizer(),
                    mapping: Self.desk)
            }
            let change = Change.allCases[Int(seed) % Change.allCases.count]
            var sameGrips = true
            var sameEvents = true
            var count = 0
            for (i, hands) in scene.enumerated() {
                let altered = Self.altered(hands, change, rng: &rng)
                let a = engines[0].process(Self.frame(hands, i))
                let b = engines[1].process(Self.frame(altered, i))
                if a.roles.map({ $0 == .penGrip }) != b.roles.map({ $0 == .penGrip }) {
                    sameGrips = false
                    break
                }
                if a.navigation != b.navigation { sameEvents = false }
                count += a.navigation.count
            }
            guard sameGrips else { continue }
            compared += 1
            events += count
            if !sameEvents { differing.append(seed) }
        }
        print("Index/middle only (engine): \(compared) of \(tried) seeds compared, \(events) events, \(differing)")
        #expect(compared >= wanted)
        #expect(differing.isEmpty)
        #expect(events > 2 * wanted)
    }

    /// The per-frame pose and the followed tips of one hand do not depend on the other fingers either.
    @Test func poseAndTipsIgnoreTheOtherFingers() {
        var differing = 0
        for seed: UInt64 in 20_001...20_200 {
            var rng = SeededRandom(seed: seed)
            for hands in Self.scene(seed: seed).prefix(5) {
                for (i, hand) in Self.altered(hands, .mixed, rng: &rng).enumerated() {
                    let a = PointingClassifier.measure(hands[i], imageSize: Self.size)
                    let b = PointingClassifier.measure(hand, imageSize: Self.size)
                    let scaleA = PointingClassifier.pointingScale(hands[i], imageSize: Self.size)
                    let scaleB = PointingClassifier.pointingScale(hand, imageSize: Self.size)
                    let anchorA = PointingTracker.anchor(hands[i], imageSize: Self.size)
                    let anchorB = PointingTracker.anchor(hand, imageSize: Self.size)
                    if a != b || scaleA != scaleB || anchorA != anchorB { differing += 1 }
                }
            }
        }
        #expect(differing == 0)
    }
}
