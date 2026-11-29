import DeskNotesTestSupport
import Foundation
import Testing

@testable import DeskNotesCore

/// Real-like Desk View gesture scenes (`DeskViewGestureHand`): resting fingers, flat and spread hands, wrist off-frame,
/// Vision dropouts, thumb/index label swaps and scrambled tips.
private enum RealLike {
    static let size = Vec2(960, 720)
    static let image = BGRAImage(width: 960, height: 720, pixels: [UInt8](repeating: 0, count: 960 * 720 * 4))
    static let luma = LumaImage(width: 960, height: 720)
    static let one = HandRole.pointing(fingers: [.index])
    static let two = HandRole.pointing(fingers: [.index, .middle])

    static func frame(_ hands: [HandObservation], t: TimeInterval) -> FrameInput {
        FrameInput(timestamp: t, image: image, luma: luma, hands: hands)
    }

    /// Classifier + recognizer over a sequence of (possibly missing) observations at 30 fps.
    struct Pipeline {
        var classifier = HandRoleClassifier()
        var recognizer = GestureRecognizer()
        var frameIndex = 0
        /// Events per frame.
        var events: [[NavigationEvent]] = []
        /// The hand's role per frame (`.idle` without a hand).
        var roles: [HandRole] = []

        mutating func step(_ hand: HandObservation?) {
            let frame = RealLike.frame(hand.map { [$0] } ?? [], t: Double(frameIndex) / 30)
            let roles = classifier.classify(frame)
            self.roles.append(roles.first ?? .idle)
            events.append(recognizer.update(frame, roles: roles, mapping: IdentityDeskMapping()))
            frameIndex += 1
        }

        /// Pan deltas (pixel space, identity mapping) in order.
        var pans: [Vec2] {
            events.flatMap { $0 }.compactMap { e -> Vec2? in
                if case .pan(let d) = e { return d * RealLike.size }
                return nil
            }
        }

        var zoomProduct: Double {
            events.flatMap { $0 }.reduce(1) { acc, e in
                if case .zoom(let s, _) = e { return acc * s }
                return acc
            }
        }

        /// Per frame: whether a gesture is active (from its first pan/zoom up to its `.ended`).
        var active: [Bool] {
            var on = false
            return events.map { frameEvents in
                for e in frameEvents { on = e != .ended }
                return on
            }
        }
    }
}

@Suite struct PointingClassifierTests {
    /// Single-frame accuracy per pose: rotation −0.6…0.6 rad, knuckle width 120–380 px, both hands, jitter 3 % of the
    /// knuckle width, wrist off-frame (unreported).
    @Test func realLikePosesClassifyPerFrame() {
        var rng = SeededRandom(seed: 54)
        let classifier = HandRoleClassifier()
        let poses: [(DeskViewGesturePose, HandRole, String)] = [
            (.pointResting, RealLike.one, "pointResting"), (.flat, .idle, "flat"),
            (.spread(0.45), RealLike.two, "spread0.45"), (.spread(0.6), RealLike.two, "spread0.6"),
        ]
        for (pose, expected, name) in poses {
            var correct = 0
            var total = 0
            for rotation in stride(from: -0.6, through: 0.6, by: 0.15) {
                for width in [120.0, 200.0, 300.0, 380.0] {
                    for chirality in [Chirality.right, .left] {
                        let hand = DeskViewGestureHand(
                            pose: pose, knuckles: Vec2(480, 640), knuckleWidth: width, rotation: rotation,
                            chirality: chirality)
                        for _ in 0..<5 {
                            let obs = hand.observation(
                                imageSize: RealLike.size, artifacts: DeskViewArtifacts(jitter: 0.03), rng: &rng)
                            total += 1
                            if classifier.instantaneousRole(obs, imageSize: RealLike.size) == expected { correct += 1 }
                        }
                    }
                }
            }
            let accuracy = Double(correct) / Double(total)
            print("Real-like pose \(name): \(String(format: "%.4f", accuracy)) of \(total)")
            #expect(accuracy >= 0.95, "\(name) accuracy \(accuracy)")
        }
    }

    @Test func thumbLabelOnIndexTipStillPointsAtTheIndexTip() throws {
        var rng = SeededRandom(seed: 1)
        let hand = DeskViewGestureHand(pose: .pointResting, knuckles: Vec2(520, 650), rotation: -0.4)
        let obs = hand.observation(
            imageSize: RealLike.size, artifacts: DeskViewArtifacts(jitter: 0, thumbLabelOnIndexTip: true), rng: &rng)
        #expect(obs.point(.indexTip) == nil)
        #expect(HandRoleClassifier().instantaneousRole(obs, imageSize: RealLike.size) == RealLike.one)
        let tips = PointingClassifier().trackedTips(for: [.index], in: obs, imageSize: RealLike.size)
        let tip = try #require(tips.first)
        let error = tip.distance(to: hand.tip(.index))
        #expect(error < 1)
    }

    /// A writing hand seen from above: the real thumb reaches past the (bent) index tip. The thumb label must not
    /// stand in for the pointer when the index tip is reported elsewhere.
    @Test func leadingRealThumbWithIndexTipIsNotPointing() {
        var rng = SeededRandom(seed: 3)
        let hand = DeskViewGestureHand(pose: .pointResting, knuckles: Vec2(520, 640), rotation: -0.3)
        let width = hand.knuckleWidth
        let forward = Vec2(sin(hand.rotation), -cos(hand.rotation))
        let across = Vec2(cos(hand.rotation), sin(hand.rotation))
        let joints = hand.pixelJoints()
        var obs = hand.observation(imageSize: RealLike.size, artifacts: DeskViewArtifacts(jitter: 0), rng: &rng)
        // Index bent (tip folded back behind its PIP); thumb tip 0.3 knuckle widths beyond where the index tip was, to the side.
        let indexTip = joints[.indexPIP]! - forward * (0.1 * width)
        let thumbTip = joints[.indexTip]! + forward * (0.3 * width) - across * (0.3 * width)
        obs.joints[.indexTip] = JointPoint(location: indexTip / RealLike.size, confidence: 0.9)
        obs.joints[.thumbTip] = JointPoint(location: thumbTip / RealLike.size, confidence: 0.9)
        let role = PointingClassifier().role(obs, imageSize: RealLike.size)
        #expect(role == .idle)
        let m = PointingClassifier.measure(obs, imageSize: RealLike.size)
        #expect(m?.pointer == .index)
    }

    /// Only index and middle parted while ring and little stay together (a hand letting go of a pen): not a zoom.
    @Test func partedIndexWithClosedOuterFingersIsNotTwoFingers() {
        var rng = SeededRandom(seed: 4)
        let hand = DeskViewGestureHand(pose: .flat, knuckles: Vec2(520, 640), rotation: -0.3)
        let across = Vec2(cos(hand.rotation), sin(hand.rotation))
        var obs = hand.observation(imageSize: RealLike.size, artifacts: DeskViewArtifacts(jitter: 0), rng: &rng)
        for joint in [HandJoint.indexDIP, .indexTip] {
            let p = obs.joints[joint]!.location * RealLike.size - across * (0.3 * hand.knuckleWidth)
            obs.joints[joint] = JointPoint(location: p / RealLike.size, confidence: 0.9)
        }
        let m = PointingClassifier.measure(obs, imageSize: RealLike.size)
        let spread = m?.pairSpread ?? 0
        let outer = m?.outerSpread ?? 1
        #expect(spread > 0.4)
        #expect(outer < 0.26)
        #expect(PointingClassifier().role(obs, imageSize: RealLike.size) == .idle)
    }

    /// A resting spread hand with 3 % landmark jitter for 3 s neither zooms nor pans noticeably (several seeds).
    @Test(arguments: [UInt64(15), 16, 17, 18, 19, 20, 21, 22, 23, 24])
    func stationarySpreadHandDoesNotDrift(seed: UInt64) {
        var noise = SeededRandom(seed: seed)
        var p = RealLike.Pipeline()
        let hand = DeskViewGestureHand(pose: .spread(0.5), knuckles: Vec2(470, 640), rotation: -0.2)
        for _ in 0..<90 {
            p.step(hand.observation(imageSize: RealLike.size, artifacts: DeskViewArtifacts(jitter: 0.03), rng: &noise))
        }
        let zoom = p.zoomProduct
        let path = p.pans.reduce(0) { $0 + $1.length }
        print("Stationary spread hand seed \(seed): zoom product \(zoom), pan path \(path) px")
        #expect(zoom >= 0.97 && zoom <= 1.03)
        #expect(path < 10)
    }

    /// A hand that leaves and comes back already spread differently must not zoom against its old distances.
    @Test(arguments: [(0.4, 0.6, 10), (0.4, 0.6, 8), (0.4, 0.6, 60), (0.6, 0.45, 10)])
    func returningHandDoesNotZoomAgainstStaleDistances(from: Double, to: Double, absent: Int) {
        var noise = SeededRandom(seed: 21)
        var p = RealLike.Pipeline()
        func hand(_ spread: Double) -> DeskViewGestureHand {
            DeskViewGestureHand(pose: .spread(spread), knuckles: Vec2(470, 640), rotation: -0.2)
        }
        for _ in 0..<30 {
            p.step(
                hand(from).observation(
                    imageSize: RealLike.size, artifacts: DeskViewArtifacts(jitter: 0.01), rng: &noise))
        }
        for _ in 0..<absent { p.step(nil) }
        for _ in 0..<60 {
            p.step(
                hand(to).observation(imageSize: RealLike.size, artifacts: DeskViewArtifacts(jitter: 0.01), rng: &noise))
        }
        let zoom = p.zoomProduct
        print("Returning hand \(from)→\(to) after \(absent) frames: zoom product \(zoom)")
        #expect(zoom >= 0.97 && zoom <= 1.03)
    }

    /// A resting pointing hand at 3 % landmark jitter for 5 s does not move the canvas (hand-relative pan dead zone).
    @Test(arguments: [UInt64(31), 32, 33, 34, 35, 36, 37, 38, 39, 40])
    func stillPointingHandDoesNotPan(seed: UInt64) {
        var noise = SeededRandom(seed: seed)
        var p = RealLike.Pipeline()
        let hand = DeskViewGestureHand(pose: .pointResting, knuckles: Vec2(480, 640), rotation: -0.3)
        for _ in 0..<150 {
            p.step(hand.observation(imageSize: RealLike.size, artifacts: DeskViewArtifacts(jitter: 0.03), rng: &noise))
        }
        let path = p.pans.reduce(0) { $0 + $1.length }
        let pointed = p.roles.contains(RealLike.one)
        print("Still pointing hand seed \(seed): pan path \(path) px")
        #expect(pointed)
        #expect(path < 15)
    }

    /// A deliberate slow pan (200 px in 2 s, 3.3 px per frame) is reproduced within 10 %, without a sticky start.
    @Test(arguments: [UInt64(41), 42, 43, 44, 45])
    func slowPanIsReproduced(seed: UInt64) {
        var noise = SeededRandom(seed: seed)
        var p = RealLike.Pipeline()
        let start = Vec2(560, 620)
        let direction = Vec2(-0.6, -0.8)
        let travel = 200.0
        let moving = 60
        for i in 0..<120 {
            let progress = Double(min(max(i - 20, 0), moving)) / Double(moving)
            let hand = DeskViewGestureHand(
                pose: .pointResting, knuckles: start + direction * (travel * progress), rotation: -0.3)
            p.step(hand.observation(imageSize: RealLike.size, artifacts: DeskViewArtifacts(jitter: 0.02), rng: &noise))
        }
        let total = p.pans.reduce(Vec2.zero, +)
        let along = total.dot(direction)
        let alongError = abs(along - travel) / travel
        let firstPan = p.events.firstIndex { e in e.contains { if case .pan = $0 { true } else { false } } } ?? -1
        let onset = firstPan - 20
        print("Slow pan seed \(seed): along \(along) px of \(travel), first pan \(onset) frames after motion began")
        #expect(alongError < 0.1)
        #expect(onset <= 10)
    }

    /// A resting spread hand at 3 % jitter for 10 s: zoom stays within ±5 % on at least 45 of 50 seeds.
    @Test func stillSpreadHandDoesNotDriftForTenSeconds() {
        var within = 0
        for seed: UInt64 in 61...110 {
            var noise = SeededRandom(seed: seed)
            var p = RealLike.Pipeline()
            let hand = DeskViewGestureHand(pose: .spread(0.5), knuckles: Vec2(470, 640), rotation: -0.2)
            for _ in 0..<300 {
                p.step(
                    hand.observation(imageSize: RealLike.size, artifacts: DeskViewArtifacts(jitter: 0.03), rng: &noise))
            }
            let zoom = p.zoomProduct
            print("10 s spread hand seed \(seed): zoom product \(zoom)")
            if zoom >= 0.95 && zoom <= 1.05 { within += 1 }
        }
        print("10 s spread hand: \(within) of 50 seeds within ±5 %")
        #expect(within >= 45)
    }

    /// Slow spreads (0.4 → 0.6 over 2 and 3 s) zoom by the true tip-distance ratio: re-locking during the motion
    /// loses nothing.
    @Test(arguments: [60, 90])
    func slowSpreadReproducesTheRatio(frames: Int) {
        func hand(_ spread: Double) -> DeskViewGestureHand {
            DeskViewGestureHand(pose: .spread(spread), knuckles: Vec2(470, 640), rotation: -0.2)
        }
        let truth =
            hand(0.6).tip(.index).distance(to: hand(0.6).tip(.middle))
            / hand(0.4).tip(.index).distance(to: hand(0.4).tip(.middle))
        for seed: UInt64 in 91...95 {
            var noise = SeededRandom(seed: seed)
            var p = RealLike.Pipeline()
            for i in 0..<(frames + 60) {
                let t = Double(min(max(i - 20, 0), frames)) / Double(frames)
                p.step(
                    hand(0.4 + 0.2 * t).observation(
                        imageSize: RealLike.size, artifacts: DeskViewArtifacts(jitter: 0.01), rng: &noise))
            }
            let zoom = p.zoomProduct
            let error = abs(zoom / truth - 1)
            print("Slow spread over \(frames) frames, seed \(seed): zoom \(zoom) vs \(truth)")
            #expect(error < 0.1)
        }
    }

    /// After a spread and a rest long enough to re-lock, a second small spread (+9 % tip distance) still zooms.
    @Test func secondSpreadAfterARestZooms() {
        func hand(_ spread: Double) -> DeskViewGestureHand {
            DeskViewGestureHand(pose: .spread(spread), knuckles: Vec2(470, 640), rotation: -0.2)
        }
        func distance(_ spread: Double) -> Double { hand(spread).tip(.index).distance(to: hand(spread).tip(.middle)) }
        // Spread whose tip distance is 9 % larger than at 0.5.
        var second = 0.5
        while distance(second) < distance(0.5) * 1.09 { second += 0.001 }
        for seed: UInt64 in 96...100 {
            var noise = SeededRandom(seed: seed)
            var p = RealLike.Pipeline()
            var spreads: [Double] = Array(repeating: 0.4, count: 10)
            spreads += (1...10).map { 0.4 + 0.01 * Double($0) }
            spreads += Array(repeating: 0.5, count: 50)
            let restEnd = spreads.count
            spreads += (1...6).map { 0.5 + (second - 0.5) * Double($0) / 6 }
            spreads += Array(repeating: second, count: 30)
            for spread in spreads {
                p.step(
                    hand(spread).observation(
                        imageSize: RealLike.size, artifacts: DeskViewArtifacts(jitter: 0.01), rng: &noise))
            }
            let later = p.events[restEnd...].joined().reduce(1.0) { acc, e in
                if case .zoom(let s, _) = e { return acc * s }
                return acc
            }
            print("Second spread after a rest, seed \(seed): zoom \(later) (target ×1.09)")
            #expect(later >= 1.06)
        }
    }

    /// A hand letting go of the pen and spreading during the pen-grip cooldown does not zoom when the cooldown ends.
    @Test func spreadDuringPenCooldownDoesNotZoomLater() {
        var noise = SeededRandom(seed: 101)
        var recognizer = GestureRecognizer()
        var events: [NavigationEvent] = []
        func hand(_ spread: Double) -> DeskViewGestureHand {
            DeskViewGestureHand(pose: .spread(spread), knuckles: Vec2(470, 640), rotation: -0.2)
        }
        for i in 0..<70 {
            let spread = 0.35 + 0.25 * Double(min(max(i - 10, 0), 10)) / 10
            let obs = hand(spread).observation(
                imageSize: RealLike.size, artifacts: DeskViewArtifacts(jitter: 0.01), rng: &noise)
            let role: HandRole = i < 10 ? .penGrip : RealLike.two
            let frame = RealLike.frame([obs], t: Double(i) / 30)
            events += recognizer.update(frame, roles: [role], mapping: IdentityDeskMapping())
        }
        let zoom = events.reduce(1.0) { acc, e in
            if case .zoom(let s, _) = e { return acc * s }
            return acc
        }
        print("Spread during pen cooldown: zoom \(zoom)")
        #expect(zoom >= 0.97 && zoom <= 1.03)
    }

    /// Very slow pans keep moving once started: no stall longer than 6 frames at 1 px per frame with 2 % jitter, or
    /// at 0.5 px per frame with 1 % jitter (the same speed-to-jitter ratio; at 2 % jitter, 0.5 px per frame takes
    /// about 40 frames to tell from a still hand).
    @Test(arguments: [(1.0, 0.02), (0.5, 0.01)])
    func verySlowPanDoesNotStall(speed: Double, jitter: Double) {
        for seed: UInt64 in 111...115 {
            var noise = SeededRandom(seed: seed)
            var p = RealLike.Pipeline()
            let direction = Vec2(-0.6, -0.8)
            let moving = 150
            for i in 0..<(20 + moving) {
                let travel = speed * Double(max(i - 20, 0))
                let hand = DeskViewGestureHand(
                    pose: .pointResting, knuckles: Vec2(560, 640) + direction * travel, rotation: -0.3)
                p.step(
                    hand.observation(
                        imageSize: RealLike.size, artifacts: DeskViewArtifacts(jitter: jitter), rng: &noise))
            }
            let panFrames = p.events.indices.filter { i in
                i >= 20 && p.events[i].contains { if case .pan = $0 { true } else { false } }
            }
            // Stalls after the pan has started moving with the finger (its first 40 frames may wait in the dead zone).
            let started = panFrames.filter { $0 >= 60 }
            var longest = 0
            for (a, b) in zip(started, started.dropFirst()) { longest = max(longest, b - a - 1) }
            if let last = started.last { longest = max(longest, p.events.count - 1 - last) }
            print(
                "Very slow pan \(speed) px/frame seed \(seed): longest stall \(longest) frames, \(started.count) pan frames"
            )
            #expect(!started.isEmpty)
            #expect(longest <= 6)
        }
    }

    /// After a real spread, a long still rest at 3 % jitter re-locks the zoom: it no longer drifts.
    @Test func zoomRelocksDuringALongRest() {
        var within = 0
        for seed: UInt64 in 71...80 {
            var noise = SeededRandom(seed: seed)
            var p = RealLike.Pipeline()
            func hand(_ spread: Double) -> DeskViewGestureHand {
                DeskViewGestureHand(pose: .spread(spread), knuckles: Vec2(470, 640), rotation: -0.2)
            }
            for i in 0..<330 {
                let t = Double(min(max(i - 10, 0), 20)) / 20
                let artifacts = DeskViewArtifacts(jitter: i < 30 ? 0.01 : 0.03)
                p.step(hand(0.4 + 0.2 * t).observation(imageSize: RealLike.size, artifacts: artifacts, rng: &noise))
            }
            let atRest = p.events[0..<45].joined().reduce(1.0) { acc, e in
                if case .zoom(let s, _) = e { return acc * s }
                return acc
            }
            let drift = p.zoomProduct / atRest
            print("Re-lock seed \(seed): zoom at rest start \(atRest), drift over the rest \(drift)")
            if drift >= 0.95 && drift <= 1.05 && atRest > 1.2 { within += 1 }
        }
        #expect(within >= 9)
    }

    /// Index and middle tips lost for a while on a hand that stays in view, coming back spread differently: no zoom
    /// against the old distance.
    @Test(arguments: [(0.4, 0.6, 10), (0.4, 0.6, 20), (0.6, 0.45, 12)])
    func tipDropoutDoesNotZoomAgainstStaleDistances(from: Double, to: Double, dropout: Int) {
        var noise = SeededRandom(seed: 22)
        var p = RealLike.Pipeline()
        func hand(_ spread: Double) -> DeskViewGestureHand {
            DeskViewGestureHand(pose: .spread(spread), knuckles: Vec2(470, 640), rotation: -0.2)
        }
        let tips: Set<HandJoint> = [.indexTip, .middleTip]
        for _ in 0..<30 {
            p.step(
                hand(from).observation(
                    imageSize: RealLike.size, artifacts: DeskViewArtifacts(jitter: 0.01), rng: &noise))
        }
        for i in 0..<dropout {
            let spread = from + (to - from) * Double(i + 1) / Double(dropout)
            let artifacts = DeskViewArtifacts(jitter: 0.01, dropped: tips)
            p.step(hand(spread).observation(imageSize: RealLike.size, artifacts: artifacts, rng: &noise))
        }
        for _ in 0..<60 {
            p.step(
                hand(to).observation(imageSize: RealLike.size, artifacts: DeskViewArtifacts(jitter: 0.01), rng: &noise))
        }
        let zoom = p.zoomProduct
        print("Tip dropout \(from)→\(to) over \(dropout) frames: zoom product \(zoom)")
        #expect(zoom >= 0.97 && zoom <= 1.03)
    }

    /// A quick spread right as the hand turns from pointing to a two-finger pose (the role switch takes a few frames)
    /// still zooms, and the catch-up is spread over several small steps.
    @Test(arguments: [UInt64(81), 82, 83, 84, 85])
    func quickSpreadAtTwoFingerOnsetZooms(seed: UInt64) {
        var noise = SeededRandom(seed: seed)
        var p = RealLike.Pipeline()
        let knuckles = Vec2(470, 640)
        func spread(_ s: Double) -> DeskViewGestureHand {
            DeskViewGestureHand(pose: .spread(s), knuckles: knuckles, rotation: -0.2)
        }
        var poses: [DeskViewGestureHand] = Array(
            repeating: DeskViewGestureHand(pose: .pointResting, knuckles: knuckles, rotation: -0.2), count: 20)
        poses += [0.3, 0.36, 0.42, 0.48, 0.54].map(spread)
        poses += Array(repeating: spread(0.54), count: 25)
        for hand in poses {
            p.step(hand.observation(imageSize: RealLike.size, artifacts: DeskViewArtifacts(jitter: 0.015), rng: &noise))
        }
        let truth =
            spread(0.54).tip(.index).distance(to: spread(0.54).tip(.middle))
            / spread(0.3).tip(.index).distance(to: spread(0.3).tip(.middle))
        let steps = p.events.joined().compactMap { e -> Double? in
            if case .zoom(let s, _) = e { return s }
            return nil
        }
        let largest = steps.map { max($0, 1 / $0) }.max() ?? 1
        let zoom = p.zoomProduct
        print(
            "Quick onset spread seed \(seed): zoom \(zoom) vs \(truth), largest step \(largest), \(steps.count) steps")
        let minimum: Double = 1 + (truth - 1) * 0.6
        #expect(zoom > minimum)
        #expect(largest < 1.1)
    }

    /// Frames too sparse to judge keep a pointing role only for `maxNoEvidenceFrames`, then it turns idle.
    @Test func pointingWithoutEvidenceExpires() {
        var rng = SeededRandom(seed: 5)
        var classifier = HandRoleClassifier()
        let hand = DeskViewGestureHand(pose: .pointResting, knuckles: Vec2(480, 640))
        let distal = Set(HandJoint.allCases).subtracting([.indexMCP, .middleMCP, .ringMCP, .littleMCP, .wrist])
        var roles: [HandRole] = []
        for i in 0..<20 {
            let artifacts = DeskViewArtifacts(dropped: i < 5 ? [] : distal)
            let obs = hand.observation(imageSize: RealLike.size, artifacts: artifacts, rng: &rng)
            roles.append(classifier.classify(RealLike.frame([obs], t: Double(i) / 30))[0])
        }
        let limit = HandRoleClassifier.Parameters().maxNoEvidenceFrames
        #expect(roles[4] == RealLike.one)
        #expect(roles[4 + limit] == RealLike.one)
        #expect(roles[5 + limit] == .idle)
    }

    /// The lone-track rule must not hand a pointing role to a hand that appears far away.
    @Test func loneTrackRoleDoesNotJumpToADistantHand() {
        var rng = SeededRandom(seed: 6)
        var classifier = HandRoleClassifier()
        let near = DeskViewGestureHand(pose: .pointResting, knuckles: Vec2(250, 640), knuckleWidth: 150)
        let far = DeskViewGestureHand(pose: .flat, knuckles: Vec2(250 + 150 * 3.5, 640), knuckleWidth: 150)
        var last: HandRole = .idle
        for i in 0..<8 {
            let obs = near.observation(imageSize: RealLike.size, rng: &rng)
            last = classifier.classify(RealLike.frame([obs], t: Double(i) / 30))[0]
        }
        #expect(last == RealLike.one)
        _ = classifier.classify(RealLike.frame([], t: 8.0 / 30))
        let obs = far.observation(imageSize: RealLike.size, rng: &rng)
        let role = classifier.classify(RealLike.frame([obs], t: 9.0 / 30))[0]
        #expect(role == .idle)
    }

    @Test func tooFewJointsIsUndetermined() {
        var rng = SeededRandom(seed: 2)
        let hand = DeskViewGestureHand(pose: .pointResting, knuckles: Vec2(480, 640))
        let mcps: Set<HandJoint> = [.indexMCP, .middleMCP, .ringMCP, .littleMCP]
        let distal = Set(HandJoint.allCases).subtracting(mcps).subtracting([.wrist])
        let obs = hand.observation(imageSize: RealLike.size, artifacts: DeskViewArtifacts(dropped: distal), rng: &rng)
        #expect(PointingClassifier.measure(obs, imageSize: RealLike.size) == nil)
    }

    /// A resting-finger pan of 240 px with Vision dropouts (10 % of frames without a hand), thumb/index label swaps
    /// (8 %), scrambled index tips (6 %: the tip label lands on the index PIP) and missing resting fingertips (15 %).
    @Test func panSurvivesDropoutsAndScrambledFrames() {
        var rng = SeededRandom(seed: 7)
        var noise = SeededRandom(seed: 8)
        var p = RealLike.Pipeline()
        let start = Vec2(560, 640)
        let direction = Vec2(-0.6, -0.8)
        let travel = 240.0
        let moving = 60
        var movingFrames: [Int] = []
        for i in 0..<100 {
            let progress = Double(min(max(i - 10, 0), moving)) / Double(moving)
            if i >= 10 && i < 10 + moving { movingFrames.append(i) }
            let hand = DeskViewGestureHand(
                pose: .pointResting, knuckles: start + direction * (travel * progress), rotation: -0.4)
            let r = rng.nextUnit()
            var artifacts = DeskViewArtifacts(jitter: 0.01)
            if rng.nextUnit() < 0.15 { artifacts.dropped = [.middleTip, .ringTip, .littleTip] }
            if r < 0.10 {
                p.step(nil)
                continue
            } else if r < 0.18 {
                artifacts.thumbLabelOnIndexTip = true
            }
            var obs = hand.observation(imageSize: RealLike.size, artifacts: artifacts, rng: &noise)
            if r >= 0.18 && r < 0.24 { obs.joints[.indexTip] = obs.joints[.indexPIP] }
            p.step(obs)
        }
        let total = p.pans.reduce(Vec2.zero, +)
        let largest = p.pans.map(\.length).max() ?? 0
        let active = p.active
        let covered = movingFrames.filter { active[$0] }.count
        let coverage = Double(covered) / Double(movingFrames.count)
        let along = total.dot(direction)
        let alongError = abs(along - travel) / travel
        let across = abs(total.cross(direction))
        let endedEarly = p.events[0..<(10 + moving)].contains { $0.contains(.ended) }
        print(
            "Real-like pan: along \(along) px of \(travel), across \(across) px, largest event \(largest) px, "
                + "coverage \(coverage)")
        #expect(alongError < 0.1)
        #expect(across < 12)
        #expect(largest < 30)
        #expect(coverage >= 0.9)
        #expect(!endedEarly)
    }

    @Test func singleScrambledFrameDoesNotJump() {
        var rng = SeededRandom(seed: 9)
        var p = RealLike.Pipeline()
        for i in 0..<40 {
            let hand = DeskViewGestureHand(pose: .pointResting, knuckles: Vec2(500 - Double(i) * 3, 640))
            var obs = hand.observation(imageSize: RealLike.size, artifacts: DeskViewArtifacts(jitter: 0.01), rng: &rng)
            // Frame 20: Vision moves the index-tip label 150 px away (onto a resting finger).
            if i == 20 { obs.joints[.indexTip] = obs.joints[.ringTip] }
            p.step(obs)
        }
        let largest = p.pans.map(\.length).max() ?? 0
        print("Scrambled frame: largest pan event \(largest) px")
        #expect(largest < 12)
        #expect(!p.events.joined().contains(.ended))
    }

    /// Spreading the whole hand (index–middle sideways spread 0.4 → 0.6 knuckle widths) zooms in by the ratio of the
    /// index–middle tip distances, with 10 % dropouts.
    @Test func spreadHandZooms() {
        var rng = SeededRandom(seed: 11)
        var noise = SeededRandom(seed: 12)
        var p = RealLike.Pipeline()
        let knuckles = Vec2(470, 640)
        func hand(_ spread: Double) -> DeskViewGestureHand {
            DeskViewGestureHand(pose: .spread(spread), knuckles: knuckles, rotation: -0.2)
        }
        let spreading = 30
        var spreadFrames: [Int] = []
        for i in 0..<55 {
            let t = Double(min(max(i - 10, 0), spreading)) / Double(spreading)
            if i >= 10 && i < 10 + spreading { spreadFrames.append(i) }
            if rng.nextUnit() < 0.1 {
                p.step(nil)
                continue
            }
            let obs = hand(0.4 + 0.2 * t).observation(
                imageSize: RealLike.size, artifacts: DeskViewArtifacts(jitter: 0.01), rng: &noise)
            p.step(obs)
        }
        let before = hand(0.4).tip(.index).distance(to: hand(0.4).tip(.middle))
        let after = hand(0.6).tip(.index).distance(to: hand(0.6).tip(.middle))
        let truth = after / before
        let zoom = p.zoomProduct
        let zoomError = abs(zoom - truth) / truth
        let active = p.active
        let coverage = Double(spreadFrames.filter { active[$0] }.count) / Double(spreadFrames.count)
        print("Real-like zoom: product \(zoom) vs tip-distance ratio \(truth), coverage \(coverage)")
        #expect(zoomError < 0.1)
        // The first ~8 % of the spread, held for 3 frames, only engages (stationary-jitter guard): coverage < 100 %.
        #expect(coverage >= 0.6)
    }

    /// A flat hand (fingers together) sliding 150 px and resting never navigates.
    @Test func flatHandDoesNothing() {
        var noise = SeededRandom(seed: 13)
        var p = RealLike.Pipeline()
        for i in 0..<60 {
            let x = 560 - Double(min(i, 30)) * 5
            let hand = DeskViewGestureHand(pose: .flat, knuckles: Vec2(x, 640), rotation: -0.35)
            p.step(hand.observation(imageSize: RealLike.size, artifacts: DeskViewArtifacts(jitter: 0.03), rng: &noise))
        }
        let navigation = p.events.joined().filter { $0 != .ended }
        #expect(navigation.isEmpty)
    }

    /// Pointing, then flattening the hand: the pan ends within a few frames (a settled idle role, not a dropout).
    @Test func flatteningTheHandEndsThePanQuickly() throws {
        var noise = SeededRandom(seed: 14)
        var p = RealLike.Pipeline()
        for i in 0..<50 {
            let pose: DeskViewGesturePose = i < 25 ? .pointResting : .flat
            let hand = DeskViewGestureHand(pose: pose, knuckles: Vec2(560 - Double(i) * 3, 640))
            p.step(hand.observation(imageSize: RealLike.size, artifacts: DeskViewArtifacts(jitter: 0.01), rng: &noise))
        }
        let endFrame = try #require(p.events.firstIndex { $0.contains(.ended) })
        let latency = endFrame - 25
        print("Flattening: pan ended \(latency) frames after the hand flattened")
        #expect(endFrame >= 25)
        #expect(latency <= 5)
    }
}
