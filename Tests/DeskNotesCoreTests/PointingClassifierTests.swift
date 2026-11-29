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

    /// Seeds per multi-seed statistic: at least 100 in release, fewer in debug (CI) where the run time matters; a share
    /// limit then allows for the smaller sample (two binomial standard deviations).
    #if DEBUG
        private static let manySeeds = 24
        private static let smallSample = true
    #else
        private static let manySeeds = 120
        private static let smallSample = false
    #endif

    private static func shareLimit(_ limit: Double, runs: Int) -> Double {
        guard smallSample else { return limit }
        let spread = 2 * (limit * (1 - limit) / Double(max(runs, 1))).squareRoot()
        return limit + spread
    }

    private static func seeds(from first: UInt64) -> [UInt64] {
        (0..<UInt64(manySeeds)).map { first + $0 }
    }

    private static func fraction(_ values: [Double], where test: (Double) -> Bool) -> Double {
        Double(values.filter(test).count) / Double(max(values.count, 1))
    }

    private static func percentile(_ values: [Double], _ q: Double) -> Double {
        let sorted = values.sorted()
        guard !sorted.isEmpty else { return 0 }
        return sorted[min(sorted.count - 1, Int(Double(sorted.count) * q))]
    }

    private static func spreadHand(_ spread: Double) -> DeskViewGestureHand {
        DeskViewGestureHand(pose: .spread(spread), knuckles: Vec2(470, 640), rotation: -0.2)
    }

    private static func tipDistance(_ spread: Double) -> Double {
        spreadHand(spread).tip(.index).distance(to: spreadHand(spread).tip(.middle))
    }

    private static func zoomProduct(_ events: ArraySlice<[NavigationEvent]>) -> Double {
        events.joined().reduce(1.0) { acc, e in
            if case .zoom(let s, _) = e { return acc * s }
            return acc
        }
    }

    /// A resting pointing hand that turns into a still spread (no spread motion) rarely zooms: the share of runs
    /// (seeds × 2 spreads) leaving ±3 % stays under the limit (a young running average is no settled reference).
    /// Fresh 500-run evaluation: 0 % at 2 % jitter (development 0.5 %), 0.6 % at 2.5 % (2.8 %), 4.8 % at 3 % (9 %).
    @Test(arguments: [(0.025, 0.015), (0.03, 0.065)])
    func pointingHandTurningIntoASpreadDoesNotZoom(jitter: Double, limit: Double) {
        let knuckles = Vec2(470, 640)
        let point = DeskViewGestureHand(pose: .pointResting, knuckles: knuckles, rotation: -0.2)
        var zooms: [Double] = []
        // 100 seeds in debug too: fewer runs would not tell this apart from development.
        for seed: UInt64 in 1...100 {
            for spread in [0.45, 0.6] {
                var noise = SeededRandom(seed: seed)
                var p = RealLike.Pipeline()
                let spreadHand = DeskViewGestureHand(pose: .spread(spread), knuckles: knuckles, rotation: -0.2)
                for i in 0..<80 {
                    let hand = i < 20 ? point : spreadHand
                    let artifacts = DeskViewArtifacts(jitter: jitter)
                    p.step(hand.observation(imageSize: RealLike.size, artifacts: artifacts, rng: &noise))
                }
                zooms.append(p.zoomProduct)
            }
        }
        let outside = Self.fraction(zooms) { $0 < 0.97 || $0 > 1.03 }
        print("Pointing → spread at \(jitter) jitter: \(outside) of \(zooms.count) runs outside ±3 %")
        #expect(outside <= limit)
    }

    /// After a real zoom (spread 0.4 → 0.5), a 10 s still rest drifts no more than on development (a regression guard
    /// at its level: the share of seeds whose zoom over the rest leaves ±3 %). Fresh 500-seed evaluation: 20.0 % at
    /// 2.5 % jitter (development 19.8 %), 31.8 % at 3 % (31.6 %); on these seeds development gives 21 % and 28 %.
    @Test(arguments: [(0.025, 0.23), (0.03, 0.32)])
    func stillSpreadAfterAZoomDoesNotDrift(jitter: Double, limit: Double) {
        var drifts: [Double] = []
        for seed in Self.seeds(from: 201) {
            var noise = SeededRandom(seed: seed)
            var p = RealLike.Pipeline()
            for i in 0..<330 {
                let t = Double(min(max(i - 10, 0), 10)) / 10
                let artifacts = DeskViewArtifacts(jitter: jitter)
                p.step(
                    Self.spreadHand(0.4 + 0.1 * t).observation(
                        imageSize: RealLike.size, artifacts: artifacts, rng: &noise))
            }
            drifts.append(Self.zoomProduct(p.events[30...]))
        }
        let outside = Self.fraction(drifts) { $0 < 0.97 || $0 > 1.03 }
        print("Still spread after a zoom at \(jitter) jitter: \(outside) of \(drifts.count) seeds drift beyond ±3 %")
        #expect(outside <= Self.shareLimit(limit, runs: drifts.count))
    }

    /// A pan of 150 px (3.3 px per frame) that stops: from 10 frames after the stop (the smoothing lag caught up) the
    /// canvas creeps on by at most 5 px (median) and 12 px (90th percentile); at most 10 % of seeds creep more than
    /// 12 px; the pan still covers the travel. Fresh 300-seed evaluation at 3 % jitter: median 0, p90 5 px, 4 % over
    /// 12 px (development: median 26 px, p90 42 px, 98 % over 12 px).
    @Test(arguments: [0.02, 0.03])
    func panStopsWithoutCreeping(jitter: Double) {
        let direction = Vec2(-0.6, -0.8)
        let travel = 150.0
        let stop = 65
        var creeps: [Double] = []
        var alongs: [Double] = []
        for seed in Self.seeds(from: 1001) {
            var noise = SeededRandom(seed: seed)
            var p = RealLike.Pipeline()
            for i in 0..<(stop + 90) {
                let progress = Double(min(max(i - 20, 0), stop - 20)) / Double(stop - 20)
                let hand = DeskViewGestureHand(
                    pose: .pointResting, knuckles: Vec2(560, 640) + direction * (travel * progress), rotation: -0.3)
                p.step(
                    hand.observation(
                        imageSize: RealLike.size, artifacts: DeskViewArtifacts(jitter: jitter), rng: &noise))
            }
            let late = p.events[(stop + 10)...].joined().compactMap { e -> Double? in
                if case .pan(let d) = e { return (d * RealLike.size).length }
                return nil
            }
            creeps.append(late.reduce(0, +))
            alongs.append(p.pans.reduce(Vec2.zero, +).dot(direction))
        }
        let median = Self.percentile(creeps, 0.5)
        let p90 = Self.percentile(creeps, 0.9)
        let over = Self.fraction(creeps) { $0 > 12 }
        let shortest = alongs.min() ?? 0
        print(
            "Pan stop at \(jitter) jitter: creep median \(median) px, p90 \(p90) px, \(over) over 12 px, shortest \(shortest)"
        )
        #expect(median <= 5)
        #expect(p90 <= 12)
        #expect(over <= Self.shareLimit(0.1, runs: creeps.count))
        #expect(shortest >= 0.85 * travel)
    }

    /// After a spread and a rest long enough to re-lock, a second move: pinching back 0.5 → 0.45 or spreading a
    /// further +9 % (tip distance). It must not be lost (share of seeds zooming under 1 %), reach half its zoom
    /// promptly (median frames from the move's start), and reproduce the tip-distance ratio. Fresh 200-seed
    /// evaluation (development in brackets):
    /// - pinch back at 1 % jitter: never lost (0 %), half the zoom after 8 frames (never: development loses about
    ///   twice the leash), 7 % beyond 4 % of the ratio (87 %);
    /// - pinch back at 2 % jitter: 8.5 % lost (8 %), 15 frames (15), 14 % beyond 4 % (14 %);
    /// - +9 % spread at 2 % jitter: 2 % lost (2 %), 10 frames (10).
    @Test(arguments: [
        (true, 0.01, 0.02, 10, 0.12), (true, 0.02, 0.15, 17, 0.25), (false, 0.02, 0.06, 12, 1.0),
        (false, 0.01, 0.02, 10, 1.0),
    ])
    func secondMoveAfterARestZooms(
        pinchBack: Bool, jitter: Double, lostLimit: Double, latencyLimit: Int, offLimit: Double
    ) {
        var second = 0.5
        while Self.tipDistance(second) < Self.tipDistance(0.5) * 1.09 { second += 0.001 }
        let target = pinchBack ? 0.45 : second
        let truth = log(Self.tipDistance(target) / Self.tipDistance(0.5))
        var lost: [Double] = []
        var latencies: [Double] = []
        var errors: [Double] = []
        var zooms: [Double] = []
        for seed in Self.seeds(from: 2001) {
            var noise = SeededRandom(seed: seed)
            var p = RealLike.Pipeline()
            var spreads: [Double] = Array(repeating: 0.4, count: 10)
            spreads += (1...10).map { 0.4 + 0.01 * Double($0) }
            spreads += Array(repeating: 0.5, count: 50)
            let restEnd = spreads.count
            spreads += (1...6).map { 0.5 + (target - 0.5) * Double($0) / 6 }
            spreads += Array(repeating: target, count: 40)
            for spread in spreads {
                let artifacts = DeskViewArtifacts(jitter: jitter)
                p.step(Self.spreadHand(spread).observation(imageSize: RealLike.size, artifacts: artifacts, rng: &noise))
            }
            var logZoom = 0.0
            var half = 99
            for frame in restEnd..<p.events.count {
                for e in p.events[frame] {
                    if case .zoom(let s, _) = e { logZoom += log(s) }
                }
                if half == 99, logZoom / truth >= 0.5 { half = frame - restEnd }
            }
            let floor: Double = log(1.01)
            lost.append(abs(logZoom) < floor ? 1 : 0)
            latencies.append(Double(half))
            errors.append(abs(exp(logZoom - truth) - 1))
            zooms.append(exp(logZoom))
        }
        let lostShare = Self.fraction(lost) { $0 > 0 }
        let latency = Self.percentile(latencies, 0.5)
        let offShare = Self.fraction(errors) { $0 > 0.04 }
        let median = Self.percentile(zooms, 0.5)
        print(
            "Second move (\(pinchBack ? "pinch back" : "+9 % spread")) at \(jitter) jitter: \(lostShare) lost, "
                + "half zoom after \(latency) frames, \(offShare) beyond 4 %, median ×\(median)")
        #expect(lostShare <= Self.shareLimit(lostLimit, runs: lost.count))
        #expect(latency <= Double(latencyLimit))
        #expect(offShare <= Self.shareLimit(offLimit, runs: errors.count))
        if !pinchBack, jitter < 0.015 {
            #expect(median >= 1.07 && median <= 1.12)
        }
    }

    /// Fingers parting late in the 15-frame pen-grip cooldown (a quick 0.35 → 0.6 spread finishing 12, 14 or 16 frames
    /// after the pen grip) do not zoom once it ends, while the same spread finishing 26 frames after it, with the hand
    /// settled, still zooms.
    @Test(arguments: [(8, false), (10, false), (12, false), (22, true)])
    func fingersPartingLateInPenCooldownDoNotZoom(start: Int, zooms: Bool) {
        var smallest = Double.infinity
        var largest = 0.0
        for seed in Self.seeds(from: 3001).prefix(20) {
            var noise = SeededRandom(seed: seed)
            var recognizer = GestureRecognizer()
            var zoom = 1.0
            for i in 0..<80 {
                let step = Double(min(max(i - 10 - start, 0), 3)) / 3
                let obs = Self.spreadHand(0.35 + 0.25 * step).observation(
                    imageSize: RealLike.size, artifacts: DeskViewArtifacts(jitter: 0.01), rng: &noise)
                let role: HandRole = i < 10 ? .penGrip : RealLike.two
                let frame = RealLike.frame([obs], t: Double(i) / 30)
                for e in recognizer.update(frame, roles: [role], mapping: IdentityDeskMapping()) {
                    if case .zoom(let s, _) = e { zoom *= s }
                }
            }
            smallest = min(smallest, zoom)
            largest = max(largest, zoom)
        }
        print("Spread at cooldown frames \(start + 1)–\(start + 3): zoom ×\(smallest)…×\(largest)")
        if zooms {
            #expect(smallest >= 1.4)
        } else {
            #expect(smallest >= 0.97)
            #expect(largest <= 1.03)
        }
    }

    /// The fingertip jitter jumps from 0.5 % to 3 % across a 3-frame hand dropout or pen grip; the still pointing hand
    /// that follows drifts more than 15 px in at most 6 % / 14 % of seeds (the kept estimate stands for at least the
    /// cap until it is re-measured). Fresh 300-seed evaluation: 2 % / 8 % (development 1.7 % / 7.3 %).
    @Test(arguments: [(false, 0.06), (true, 0.14)])
    func jitterJumpAcrossADropoutDoesNotPan(penGrip: Bool, limit: Double) {
        let hand = DeskViewGestureHand(pose: .pointResting, knuckles: Vec2(480, 640), rotation: -0.3)
        var paths: [Double] = []
        for seed in Self.seeds(from: 4001) {
            var noise = SeededRandom(seed: seed)
            var classifier = HandRoleClassifier()
            var recognizer = GestureRecognizer()
            var path = 0.0
            for i in 0..<213 {
                let jitter = i < 60 ? 0.005 : 0.03
                let obs = hand.observation(
                    imageSize: RealLike.size, artifacts: DeskViewArtifacts(jitter: jitter), rng: &noise)
                let gap = i >= 60 && i < 63
                let frame = RealLike.frame(gap && !penGrip ? [] : [obs], t: Double(i) / 30)
                let classified = classifier.classify(frame)
                let roles: [HandRole] = gap && penGrip ? [.penGrip] : classified
                for e in recognizer.update(frame, roles: roles, mapping: IdentityDeskMapping()) {
                    if case .pan(let d) = e, i >= 63 { path += (d * RealLike.size).length }
                }
            }
            paths.append(path)
        }
        let over = Self.fraction(paths) { $0 > 15 }
        print("Jitter jump across a \(penGrip ? "pen grip" : "dropout"): \(over) of \(paths.count) seeds drift > 15 px")
        #expect(over <= Self.shareLimit(limit, runs: paths.count))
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
        let run = Self.runDropoutPan(artifactSeed: 7, noiseSeed: 8)
        print(
            "Real-like pan: along \(run.along) px of 240, across \(run.across) px, largest event \(run.largest) px, "
                + "coverage \(run.coverage)")
        #expect(abs(run.along - 240) / 240 < 0.1)
        #expect(run.across < 12)
        #expect(run.largest < 30)
        #expect(run.coverage >= 0.9)
        #expect(!run.endedEarly)
    }

    /// The same pan over many seeds: mean coverage at least 0.895, 10th percentile at least 0.85, and at least 95 % of
    /// seeds within 10 % of the travel. Fresh 300-seed evaluation: mean 0.905, p10 0.883, 26 % below 0.9 (development
    /// 0.878, 0.85, 68 %).
    @Test func dropoutPanCoverageOverSeeds() {
        var coverages: [Double] = []
        var errors: [Double] = []
        for seed in Self.seeds(from: 5001) {
            let run = Self.runDropoutPan(artifactSeed: seed, noiseSeed: seed + 100_000)
            coverages.append(run.coverage)
            errors.append(abs(run.along - 240) / 240)
            #expect(!run.endedEarly, "seed \(seed) ended its pan early")
        }
        let accurate = Self.fraction(errors) { $0 < 0.1 }
        let mean = coverages.reduce(0, +) / Double(coverages.count)
        let p10 = Self.percentile(coverages, 0.1)
        print("Dropout pan coverage over \(coverages.count) seeds: mean \(mean), p10 \(p10)")
        #expect(mean >= 0.895)
        #expect(p10 >= 0.85)
        #expect(accurate >= 1 - Self.shareLimit(0.05, runs: errors.count))
    }

    private struct DropoutPan {
        var along: Double
        var across: Double
        var largest: Double
        var coverage: Double
        var endedEarly: Bool
    }

    private static func runDropoutPan(artifactSeed: UInt64, noiseSeed: UInt64) -> DropoutPan {
        var rng = SeededRandom(seed: artifactSeed)
        var noise = SeededRandom(seed: noiseSeed)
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
        let active = p.active
        let covered = movingFrames.filter { active[$0] }.count
        return DropoutPan(
            along: total.dot(direction), across: abs(total.cross(direction)),
            largest: p.pans.map(\.length).max() ?? 0,
            coverage: Double(covered) / Double(movingFrames.count),
            endedEarly: p.events[0..<(10 + moving)].contains { $0.contains(.ended) })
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
