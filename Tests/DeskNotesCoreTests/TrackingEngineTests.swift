import DeskNotesTestSupport
import Foundation
import Testing

@testable import DeskNotesCore

// MARK: - Fakes

/// Seeded splitmix64 for the property test.
private struct EngineRNG {
    var state: UInt64
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
    mutating func uniform() -> Double { Double(next() >> 11) / Double(1 << 53) }
    mutating func chance(_ p: Double) -> Bool { uniform() < p }
}

/// One scripted frame of fake stage outputs.
private struct Step {
    var roles: [HandRole] = []
    var tip: Vec2? = nil
    var down = false
}

/// Shared script read by every fake stage; stages look up the step by frame timestamp (index = t * 30).
private final class Script: @unchecked Sendable {
    var steps: [Step] = []
    var gestureRoles: [[HandRole]] = []
    var detectHandIndices: [Int?] = []
    var roleResets = 0
    var tipResets = 0
    var contactResets = 0
    var gestureResets = 0
    func step(_ frame: FrameInput) -> Step {
        let i = Int((frame.timestamp * 30).rounded())
        return i < steps.count ? steps[i] : Step()
    }
}

private struct FakeRoles: HandRoleClassifying {
    let script: Script
    mutating func classify(_ frame: FrameInput) -> [HandRole] { script.step(frame).roles }
    mutating func reset() { script.roleResets += 1 }
}

private struct FakeTip: PenTipDetecting {
    let script: Script
    mutating func detect(_ frame: FrameInput, handIndex: Int?) -> PenTipEstimate? {
        script.detectHandIndices.append(handIndex)
        return script.step(frame).tip.map { PenTipEstimate(position: $0, confidence: 1, source: .imageTrace) }
    }
    mutating func reset() { script.tipResets += 1 }
}

private struct FakeContact: ContactEstimating {
    let script: Script
    mutating func update(_ frame: FrameInput, tip: PenTipEstimate?) -> ContactEstimate {
        let down = script.step(frame).down
        return ContactEstimate(probability: down ? 0.9 : 0.1, isDown: down, signals: ["fake": down ? 1 : 0])
    }
    mutating func reset() { script.contactResets += 1 }
}

/// Emits `.pan` every frame some hand is pointing, `.ended` when pointing stops.
private struct FakeGestures: GestureRecognizing {
    let script: Script
    var active = false
    mutating func update(_ frame: FrameInput, roles: [HandRole], mapping: any DeskMapping) -> [NavigationEvent] {
        script.gestureRoles.append(roles)
        let pointing = roles.contains { if case .pointing = $0 { true } else { false } }
        if pointing {
            active = true
            return [.pan(delta: Vec2(0.01, 0))]
        }
        if active {
            active = false
            return [.ended]
        }
        return []
    }
    mutating func reset() {
        script.gestureResets += 1
        active = false
    }
}

// MARK: - Helpers

private let tinyImage = BGRAImage(width: 4, height: 4, pixels: [UInt8](repeating: 128, count: 64))

private func hand(at p: Vec2) -> HandObservation {
    var joints: [HandJoint: JointPoint] = [:]
    for j in HandJoint.allCases { joints[j] = JointPoint(location: p, confidence: 1) }
    return HandObservation(joints: joints)
}

/// Timestamp of scripted frame `i` (30 fps).
private func ft(_ i: Int) -> Double { Double(i) / 30 }

private func frame(_ i: Int, hands: [HandObservation]) -> FrameInput {
    FrameInput(timestamp: ft(i), image: tinyImage, hands: hands)
}

private func makeEngine(
    _ script: Script, mapping: any DeskMapping = IdentityDeskMapping(),
    configure: (inout TrackingEngine.Configuration) -> Void = { _ in }
) -> TrackingEngine {
    var c = TrackingEngine.Configuration()
    configure(&c)
    return TrackingEngine(
        roles: FakeRoles(script: script), tip: FakeTip(script: script), contact: FakeContact(script: script),
        gestures: FakeGestures(script: script), mapping: mapping, configuration: c)
}

/// Runs every scripted step; hands are placed at the tip (or desk center) so roles have hands to index.
private func run(_ engine: inout TrackingEngine, _ script: Script, handAt: Vec2 = Vec2(0.5, 0.5)) -> [TrackingOutput] {
    script.steps.indices.map { i in
        let hands = script.steps[i].roles.map { _ in hand(at: handAt) }
        return engine.process(frame(i, hands: hands))
    }
}

private func checkInkInvariants(_ events: [InkEvent]) -> Bool {
    var active = false
    for e in events {
        switch e {
        case .began:
            if active { return false }
            active = true
        case .moved:
            if !active { return false }
        case .ended:
            if !active { return false }
            active = false
        }
    }
    return true
}

// MARK: - Tests

@Suite struct TrackingEngineTests {
    /// A straight 20-frame stroke, pen down from frame 5 through 14, tip moving 0.01 desk units per frame.
    private static func strokeScript() -> Script {
        let s = Script()
        s.steps = (0..<20).map { i in
            Step(roles: [.penGrip], tip: Vec2(0.2 + 0.01 * Double(i), 0.5), down: (5...14).contains(i))
        }
        return s
    }

    @Test func basicStrokeWithBackdating() throws {
        let script = Self.strokeScript()
        var engine = makeEngine(script)
        let outputs = run(&engine, script)
        let ink = outputs.flatMap(\.ink)
        #expect(checkInkInvariants(ink))
        #expect(ink.filter { if case .began = $0 { true } else { false } }.count == 1)
        #expect(ink.last == .ended(time: ft(15)))

        // Down edge at frame 5 back-dates 1 frame (default): began at frame 4's raw position/time, then moved for 5.
        let downFrame = outputs[5].ink
        guard case .began(let p, let time) = downFrame.first else {
            Issue.record("expected .began, got \(downFrame)")
            return
        }
        #expect(abs(p.x - 0.24) < 1e-12 && abs(p.y - 0.5) < 1e-12)
        #expect(abs(time - ft(4)) < 1e-12)
        #expect(downFrame.count == 2)
        #expect(outputs[4].ink.isEmpty)
        // One moved per frame while down (spacing 0.01 ≫ minInkSpacingDesk), none after up.
        for i in 6...14 { #expect(outputs[i].ink.count == 1) }
        for i in 16..<20 { #expect(outputs[i].ink.isEmpty) }
        // Contact estimate and timings are reported.
        #expect(outputs[7].contact.isDown && outputs[7].contact.signals["fake"] == 1)
        #expect(outputs[7].smoothedTipDesk != nil)
    }

    @Test func noBackdatingWhenDisabledAndStrokeFilterResets() {
        let script = Self.strokeScript()
        var engine = makeEngine(script) { $0.backdateFrames = 0 }
        let outputs = run(&engine, script)
        guard case .began(let p, let time) = outputs[5].ink.first else {
            Issue.record("expected .began")
            return
        }
        // Filter was reset at .began: the stroke starts exactly at the raw tip, while hover filter lags behind it.
        #expect(abs(p.x - 0.25) < 1e-12)
        #expect(abs(time - ft(5)) < 1e-12)
        #expect(outputs[5].ink.count == 1)
        let hover = outputs[5].smoothedTipDesk!
        #expect(hover.x < 0.25 - 1e-4)
    }

    @Test func backdatingNeverCrossesPreviousStroke() {
        let s = Script()
        // Down 2...4, up at 5, down again at 6 (backdate 2 would reach frame 4 — part of the previous stroke).
        s.steps = (0..<10).map { i in
            Step(roles: [.penGrip], tip: Vec2(0.1 * Double(i), 0.5), down: [2, 3, 4, 6, 7].contains(i))
        }
        var engine = makeEngine(s) { $0.backdateFrames = 2 }
        let outputs = run(&engine, s)
        #expect(checkInkInvariants(outputs.flatMap(\.ink)))
        #expect(outputs[5].ink == [.ended(time: ft(5))])
        guard case .began(_, let time) = outputs[6].ink.first else {
            Issue.record("expected .began at frame 6")
            return
        }
        #expect(time > ft(5))
    }

    @Test func minInkSpacingDropsJitter() {
        let s = Script()
        s.steps = (0..<30).map { i in
            Step(roles: [.penGrip], tip: Vec2(0.5 + (i % 2 == 0 ? 0.0001 : -0.0001), 0.5), down: i >= 2)
        }
        var engine = makeEngine(s)
        let ink = run(&engine, s).flatMap(\.ink)
        let moved = ink.filter { if case .moved = $0 { true } else { false } }
        #expect(ink.count >= 1)
        #expect(moved.isEmpty)
    }

    @Test func penHandIsFirstPenGripAndPassedToTipStage() {
        let s = Script()
        s.steps = [Step(roles: [.idle, .penGrip, .penGrip], tip: nil), Step(roles: [.idle], tip: nil)]
        var engine = makeEngine(s)
        _ = run(&engine, s)
        #expect(s.detectHandIndices == [1, nil])
    }

    @Test func penHandPrefersGripInsideDesk() throws {
        // Desk = bottom 80% of the frame; the first pen-grip hand rests on the palm rest (image y = 0.1).
        let mapping = try #require(
            QuadDeskMapping(corners: [Vec2(0, 0.2), Vec2(1, 0.2), Vec2(1, 1), Vec2(0, 1)]))
        let s = Script()
        s.steps = [Step(roles: [.penGrip, .idle, .penGrip]), Step(roles: [.penGrip, .penGrip])]
        var engine = makeEngine(s, mapping: mapping)
        let onDesk = hand(at: Vec2(0.5, 0.6))
        let onPalmRest = hand(at: Vec2(0.5, 0.1))
        _ = engine.process(frame(0, hands: [onPalmRest, onDesk, onDesk]))
        // No grip inside the desk: fall back to the first pen-grip hand.
        _ = engine.process(frame(1, hands: [onPalmRest, onPalmRest]))
        #expect(s.detectHandIndices == [2, 0])
    }

    @Test func navigationSuppressedWhileInking() {
        let s = Script()
        // Pointing hand + pen hand. Pointing pans frames 0..3; pen down 4..7; pointing continues to frame 11.
        s.steps = (0..<12).map { i in
            Step(
                roles: [.pointing(fingers: [.index]), .penGrip], tip: Vec2(0.3 + 0.01 * Double(i), 0.5),
                down: (4...7).contains(i))
        }
        var engine = makeEngine(s) { $0.backdateFrames = 0 }
        let outputs = run(&engine, s)
        for i in 0..<4 { #expect(outputs[i].navigation == [.pan(delta: Vec2(0.01, 0))]) }
        // Stroke starts at frame 4: the in-progress pan is closed with exactly one .ended, then silence.
        #expect(outputs[4].navigation == [.ended])
        for i in 5...7 { #expect(outputs[i].navigation.isEmpty) }
        // Gesture stage saw only idle hands while the stroke was active.
        for i in 4...7 { #expect(s.gestureRoles[i] == [.idle, .idle]) }
        // Stroke ends at frame 8; navigation resumes, and the recognizer's own stray .ended is not forwarded.
        #expect(outputs[8].ink == [.ended(time: ft(8))])
        #expect(outputs[8].navigation == [.pan(delta: Vec2(0.01, 0))])
    }

    @Test func whileGrippingBypassesEstimatorButReportsIt() {
        let s = Script()
        s.steps = (0..<8).map { i in
            Step(roles: i < 6 ? [.penGrip] : [.idle], tip: Vec2(0.4 + 0.01 * Double(i), 0.5), down: false)
        }
        var engine = makeEngine(s) { $0.penDownMode = .whileGripping }
        let outputs = run(&engine, s)
        // No back-dating outside .auto: began at frame 0 itself.
        #expect(outputs[0].ink.count == 1)
        guard case .began = outputs[0].ink.first else {
            Issue.record("expected .began at frame 0")
            return
        }
        #expect(outputs[3].contact.isDown == false && outputs[3].contact.probability == 0.1)
        #expect(outputs[6].ink == [.ended(time: ft(6))])
        #expect(checkInkInvariants(outputs.flatMap(\.ink)))
    }

    @Test func externalModeFollowsExternalSignal() {
        let s = Script()
        s.steps = (0..<10).map { i in Step(roles: [.idle], tip: Vec2(0.4 + 0.01 * Double(i), 0.5), down: true) }
        var engine = makeEngine(s) { $0.penDownMode = .external }
        var ink: [[InkEvent]] = []
        for i in s.steps.indices {
            engine.externalPenDown = (3...6).contains(i)
            ink.append(engine.process(frame(i, hands: [hand(at: Vec2(0.5, 0.5))])).ink)
        }
        for i in 0..<3 { #expect(ink[i].isEmpty) }
        guard case .began(let p, _) = ink[3].first else {
            Issue.record("expected .began at frame 3")
            return
        }
        #expect(abs(p.x - 0.43) < 1e-12)
        #expect(ink[7] == [.ended(time: ft(7))])
    }

    @Test func shortTipDropoutKeepsStrokeLongDropoutEndsIt() {
        let s = Script()
        // whileGripping mode: tip missing at frame 4 (1 frame), then frames 8..10 (3 frames > tolerance 2).
        s.steps = (0..<14).map { i in
            let missing = i == 4 || (8...10).contains(i)
            return Step(roles: [.penGrip], tip: missing ? nil : Vec2(0.3 + 0.01 * Double(i), 0.5))
        }
        var engine = makeEngine(s) { $0.penDownMode = .whileGripping }
        let outputs = run(&engine, s)
        let ink = outputs.flatMap(\.ink)
        #expect(checkInkInvariants(ink))
        #expect(outputs[4].ink.isEmpty)
        #expect(outputs[5].ink.count == 1)
        #expect(outputs[10].ink == [.ended(time: ft(10))])
        guard case .began = outputs[11].ink.first else {
            Issue.record("expected a new stroke at frame 11")
            return
        }
        #expect(ink.filter { if case .began = $0 { true } else { false } }.count == 2)
    }

    @Test func deskMarginIgnoresTipsAndHandsOutsideDesk() throws {
        // Desk = bottom 80% of the frame (palm rest / trackpad at the top is excluded).
        let mapping = try #require(
            QuadDeskMapping(corners: [Vec2(0, 0.2), Vec2(1, 0.2), Vec2(1, 1), Vec2(0, 1)]))
        let s = Script()
        // Tip at image y = 0.1 (desk y = -0.125): outside. Tip at image y = 0.19 (desk y = -0.0125): inside margin.
        s.steps = [
            Step(roles: [.penGrip], tip: Vec2(0.5, 0.1), down: true),
            Step(roles: [.penGrip], tip: Vec2(0.5, 0.1), down: true),
            Step(roles: [.penGrip], tip: Vec2(0.5, 0.19), down: true),
        ]
        var engine = makeEngine(s, mapping: mapping) { $0.backdateFrames = 0 }
        var outputs = run(&engine, s)
        #expect(outputs[0].ink.isEmpty && outputs[1].ink.isEmpty)
        #expect(outputs[0].smoothedTipDesk == nil)
        #expect(outputs[0].tip != nil)
        guard case .began(let p, _) = outputs[2].ink.first else {
            Issue.record("expected .began inside the margin")
            return
        }
        #expect(abs(p.y - (-0.0125)) < 1e-9)

        // Pointing hand on the palm rest (image y = 0.1) is passed to gestures as idle; on the desk it pans.
        let g = Script()
        g.steps = [Step(roles: [.pointing(fingers: [.index])])]
        var e1 = makeEngine(g, mapping: mapping)
        outputs = run(&e1, g, handAt: Vec2(0.5, 0.1))
        #expect(g.gestureRoles == [[.idle]])
        #expect(outputs[0].roles == [.idle])
        #expect(outputs[0].navigation.isEmpty)

        let h = Script()
        h.steps = [Step(roles: [.pointing(fingers: [.index])])]
        var e2 = makeEngine(h, mapping: mapping)
        outputs = run(&e2, h, handAt: Vec2(0.5, 0.6))
        #expect(h.gestureRoles == [[.pointing(fingers: [.index])]])
        #expect(outputs[0].navigation == [.pan(delta: Vec2(0.01, 0))])

        // A tighter margin rejects the y = 0.19 tip.
        let k = Script()
        k.steps = [Step(roles: [.penGrip], tip: Vec2(0.5, 0.19), down: true)]
        var e3 = makeEngine(k, mapping: mapping) {
            $0.backdateFrames = 0
            $0.deskMargin = 0.01
        }
        #expect(run(&e3, k)[0].ink.isEmpty)
    }

    @Test func resetEndsActiveStrokeOnNextProcess() {
        let s = Script()
        s.steps = (0..<10).map { i in
            Step(
                roles: [.pointing(fingers: [.index]), .penGrip], tip: Vec2(0.3 + 0.01 * Double(i), 0.5),
                down: (2...7).contains(i))
        }
        var engine = makeEngine(s) { $0.backdateFrames = 0 }
        let hands = [hand(at: Vec2(0.5, 0.5)), hand(at: Vec2(0.5, 0.5))]
        var ink: [InkEvent] = []
        for i in 0..<4 { ink += engine.process(frame(i, hands: hands)).ink }
        engine.reset()
        #expect(s.roleResets == 1 && s.tipResets == 1)
        #expect(s.contactResets == 1 && s.gestureResets == 1)
        let next = engine.process(frame(4, hands: hands))
        // Pending .ended first, then (contact still down) a fresh stroke without back-dating into pre-reset frames.
        #expect(next.ink.first == .ended(time: ft(4)))
        guard next.ink.count == 2, case .began(let p, let time) = next.ink[1] else {
            Issue.record("expected .ended then .began, got \(next.ink)")
            return
        }
        #expect(abs(p.x - 0.34) < 1e-12 && abs(time - ft(4)) < 1e-12)
        ink += next.ink
        for i in 5..<10 { ink += engine.process(frame(i, hands: hands)).ink }
        #expect(checkInkInvariants(ink))

        // reset() with nothing active emits nothing.
        engine.reset()
        #expect(engine.process(frame(10, hands: hands)).ink.isEmpty)
    }

    @Test func timingsUseInjectedClock() {
        let s = Self.strokeScript()
        final class Ticks: @unchecked Sendable { var now = 0.0 }
        let ticks = Ticks()
        var engine = TrackingEngine(
            roles: FakeRoles(script: s), tip: FakeTip(script: s), contact: FakeContact(script: s),
            gestures: FakeGestures(script: s), mapping: IdentityDeskMapping(),
            clock: {
                ticks.now += 1.5
                return ticks.now
            })
        let out = engine.process(frame(0, hands: [hand(at: Vec2(0.5, 0.5))]))
        for key in ["roles", "tip", "contact", "ink", "gestures"] { #expect(out.timings[key] == 1.5) }
        #expect(out.timings["total"] == 7.5)
    }

    /// Seeded random fake stage outputs over 10k frames, with random resets, mode switches and external toggles.
    @Test func propertyStreamInvariantsHoldOnRandomInput() {
        var rng = EngineRNG(state: 0xDE5C_0123)
        let frames = 10_000
        let s = Script()
        let roleChoices: [HandRole] = [
            .penGrip, .idle, .pointing(fingers: [.index]), .pointing(fingers: [.index, .middle]),
        ]
        var down = false
        var tip = Vec2(0.5, 0.5)
        s.steps = (0..<frames).map { _ in
            if rng.chance(0.1) { down.toggle() }
            tip += Vec2(rng.uniform() - 0.5, rng.uniform() - 0.5) * 0.05
            tip = Vec2(min(max(tip.x, -0.2), 1.2), min(max(tip.y, -0.2), 1.2))
            let roles = (0..<Int(rng.uniform() * 3)).map { _ in roleChoices[Int(rng.uniform() * 4)] }
            return Step(roles: roles, tip: rng.chance(0.15) ? nil : tip, down: rng.chance(0.05) ? !down : down)
        }
        var engine = makeEngine(s)
        var ink: [InkEvent] = []
        var navigation: [NavigationEvent] = []
        var strokeOpen = false
        var navigationDuringStroke = 0
        var lastInkTime = -Double.infinity
        var timeOrdered = true
        for i in 0..<frames {
            if rng.chance(0.005) { engine.reset() }
            if rng.chance(0.01) { engine.configuration.penDownMode = PenDownMode.allCases[Int(rng.uniform() * 3)] }
            if rng.chance(0.1) { engine.externalPenDown.toggle() }
            let handPositions = s.steps[i].roles.map { _ in hand(at: Vec2(rng.uniform() * 1.2 - 0.1, rng.uniform())) }
            let out = engine.process(frame(i, hands: handPositions))
            ink += out.ink
            navigation += out.navigation
            for e in out.ink {
                switch e {
                case .began(_, let t), .moved(_, let t), .ended(let t):
                    if t < lastInkTime { timeOrdered = false }
                    lastInkTime = t
                }
                if case .began = e { strokeOpen = true }
                if case .ended = e { strokeOpen = false }
            }
            if strokeOpen && out.navigation.contains(where: { $0 != .ended }) { navigationDuringStroke += 1 }
        }
        #expect(checkInkInvariants(ink))
        #expect(timeOrdered)
        #expect(navigationDuringStroke == 0)
        // Navigation: .ended only after a pan/zoom, never twice in a row.
        var navActive = false
        var navOK = true
        for e in navigation {
            if e == .ended {
                if !navActive { navOK = false }
                navActive = false
            } else {
                navActive = true
            }
        }
        #expect(navOK)
        let began = ink.filter { if case .began = $0 { true } else { false } }.count
        print("TrackingEngine property test: \(frames) frames, \(began) strokes, \(ink.count) ink events")
        #expect(began > 50)
    }
}

@Suite struct TrackingEngineTipSignalTests {
    /// The tip stage's `tipPath` reaches the overlay with the contact signals.
    @Test func tipPathTravelsWithTheContactSignals() {
        let size = Vec2(960, 720)
        let pen = PenSpec(tip: Vec2(0.45, 0.45), axisAngle: 0.95, length: 110, bodyWidth: 12, bodyColor: (28, 28, 32))
        let spec = SceneSpec(
            desk: .paper, pen: pen, hands: [SyntheticHand.penGripPlacement(for: pen, scale: 330, imageSize: size)],
            seed: 1)
        let rendered = SceneRenderer.render(spec)
        let frame = FrameInput(timestamp: 0, image: rendered.image, hands: rendered.hands)
        let context = PenTraceContext()
        var engine = TrackingEngine(
            roles: HandRoleClassifier(context: context), tip: PenTipDetector(context: context),
            contact: ContactEstimator(), gestures: GestureRecognizer(), mapping: IdentityDeskMapping())
        let output = engine.process(frame)
        let path = output.contact.signals["tipPath"]
        let traced =
            path == Double(PenTipDetector.TipPath.skinExit.rawValue)
            || path == Double(PenTipDetector.TipPath.fallback.rawValue)
        #expect(output.tip != nil)
        #expect(traced)
    }
}
