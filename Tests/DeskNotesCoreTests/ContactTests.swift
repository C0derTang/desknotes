import DeskNotesCore
import DeskNotesTestSupport
import Foundation
import Testing

/// Synthetic evaluation harness for `ContactEstimator`: seeded writing scenarios with varied desks, lights, pens
/// and lift heights; tips are ground truth + gaussian noise (σ = 2 px) with occasional dropouts, landmarks get
/// Vision-like jitter.
enum ContactHarness {
    static let size = Vec2(960, 720)

    struct Condition: Sendable {
        var shadowStrength: Double
        var liftRange: ClosedRange<Double> = 5...15
        var tipNoise = 2.0
        /// Probability of a single-frame tip dropout (never two in a row).
        var dropoutRate = 0.03
        /// Shadow direction relative to the pen axis (degrees, either side). Below ~30° the shadow falls under the
        /// pen and hand and is not visible.
        var lightOffAxis: ClosedRange<Double> = 35...145
    }

    struct FrameResult: Sendable {
        var truth: Bool
        var isDown: Bool
        var probability: Double
        var signals: [String: Double]
        var height: Double
    }

    struct ScenarioResult: Sendable {
        var seed: UInt64
        var lift: Double
        var desk: String
        var lightAngle: Double
        var strokes: Int
        var frames: [FrameResult]
        var milliseconds: [Double]
    }

    struct Segment: Equatable {
        var start: Int
        var end: Int  // inclusive
        var length: Int { end - start + 1 }
    }

    static let penColors: [SyntheticColor] = [
        (r: 228, g: 228, b: 222), (r: 40, g: 70, b: 170), (r: 30, g: 30, b: 34), (r: 190, g: 40, b: 40),
        (r: 240, g: 200, b: 60),
    ]

    /// Seeded writing strokes (image space): 2–4 strokes of 2–3 segments, 160–320 px each (≈ 22–44 frames).
    static func strokes(_ rng: inout SeededRandom) -> [[Vec2]] {
        let count = 2 + Int(rng.nextUnit() * 3)
        var out: [[Vec2]] = []
        for _ in 0..<count {
            var p = Vec2(0.18 + 0.5 * rng.nextUnit(), 0.2 + 0.4 * rng.nextUnit()) * size
            var stroke = [p]
            let segments = 2 + Int(rng.nextUnit() * 2)
            let total = 160 + 160 * rng.nextUnit()
            var heading = rng.nextUnit() * 2 * Double.pi
            for _ in 0..<segments {
                heading += (rng.nextUnit() - 0.5) * 2.2
                let step = total / Double(segments)
                var q = p + Vec2(cos(heading), sin(heading)) * step
                q.x = min(max(q.x, 0.1 * size.x), 0.8 * size.x)
                q.y = min(max(q.y, 0.12 * size.y), 0.7 * size.y)
                stroke.append(q)
                p = q
            }
            out.append(stroke.map { $0 / size })
        }
        return out
    }

    static func gaussianVec(_ rng: inout SeededRandom, _ sigma: Double) -> Vec2 {
        Vec2(rng.nextGaussian(), rng.nextGaussian()) * sigma
    }

    struct Scenario {
        var frames: [ScenarioFrame]
        var lift: Double
        var desk: String
        var lightAngle: Double
        var strokes: Int
        /// Generator for the per-frame tip / landmark noise.
        var rng: SeededRandom
    }

    /// Builds one seeded scenario under `condition`: strokes, lift height, desk, light, pen color and ambient.
    static func scenario(seed: UInt64, condition: Condition) -> Scenario {
        var rng = SeededRandom(seed: seed &* 0x9E37_79B9 &+ 17)
        let strokeList = strokes(&rng)
        let lift =
            condition.liftRange.lowerBound + (condition.liftRange.upperBound - condition.liftRange.lowerBound)
            * rng.nextUnit()
        let deskPick = Int(rng.nextUnit() * 4)
        let desk: DeskTexture
        let deskName: String
        switch deskPick {
        case 0:
            desk = .paper
            deskName = "paper"
        case 1:
            let gray = UInt8(90 + Int(rng.nextUnit() * 80))
            desk = .plain(gray: gray)
            deskName = "plain\(gray)"
        default:
            desk = .wood(seed: seed)
            deskName = "wood"
        }
        let side = rng.nextUnit() < 0.5 ? -1.0 : 1.0
        let offAxis =
            condition.lightOffAxis.lowerBound
            + (condition.lightOffAxis.upperBound - condition.lightOffAxis.lowerBound) * rng.nextUnit()
        let lightAngle = 0.95 + side * offAxis * Double.pi / 180
        let color = penColors[Int(rng.nextUnit() * Double(penColors.count)) % penColors.count]
        let ambient = 0.75 + 0.35 * rng.nextUnit()
        var frames = Scenarios.writingStrokes(strokes: strokeList, fps: 30, liftHeightMM: lift, seed: seed)
        for i in frames.indices {
            frames[i].spec.desk = desk
            frames[i].spec.light = LightSpec(
                direction: Vec2(cos(lightAngle), sin(lightAngle)), shadowStrength: condition.shadowStrength,
                ambient: ambient)
            frames[i].spec.pen?.bodyColor = color
        }
        return Scenario(
            frames: frames, lift: lift, desk: deskName, lightAngle: lightAngle, strokes: strokeList.count, rng: rng)
    }

    /// Runs one seeded scenario under `condition`.
    static func run(seed: UInt64, condition: Condition, parameters: ContactEstimator.Parameters = .init())
        -> ScenarioResult
    {
        let sc = scenario(seed: seed, condition: condition)
        var rng = sc.rng
        let frames = sc.frames
        var estimator = ContactEstimator(parameters: parameters)
        var results: [FrameResult] = []
        var times: [Double] = []
        var droppedLast = false
        for f in frames {
            let rendered = SceneRenderer.render(f.spec)
            let hands = rendered.hands.map { hand -> HandObservation in
                var h = hand
                for j in HandJoint.allCases {
                    guard let p = h.joints[j] else { continue }
                    h.joints[j] = JointPoint(
                        location: p.location + gaussianVec(&rng, 2.0) / size, confidence: p.confidence)
                }
                return h
            }
            let input = FrameInput(timestamp: f.timestamp, image: rendered.image, hands: hands)
            var tip: PenTipEstimate?
            // Occasional isolated dropouts (consecutive ones release by design; see `consecutiveDropoutsRelease`).
            let drop = !droppedLast && rng.nextUnit() < condition.dropoutRate
            droppedLast = drop
            if let t = rendered.trueTip, let pen = f.spec.pen, !drop {
                let noisy = t + gaussianVec(&rng, condition.tipNoise) / size
                let angle = pen.axisAngle + 0.03 * rng.nextGaussian()
                tip = PenTipEstimate(
                    position: noisy, confidence: 0.7 + 0.25 * rng.nextUnit(), source: .imageTrace,
                    axis: Vec2(cos(angle), sin(angle)), handIndex: 0)
            }
            let start = DispatchTime.now().uptimeNanoseconds
            let estimate = estimator.update(input, tip: tip)
            let elapsed = Double(DispatchTime.now().uptimeNanoseconds - start) / 1e6
            times.append(elapsed)
            results.append(
                FrameResult(
                    truth: f.penTouching, isDown: estimate.isDown, probability: estimate.probability,
                    signals: estimate.signals, height: f.spec.pen?.height ?? 0))
        }
        return ScenarioResult(
            seed: seed, lift: sc.lift, desk: sc.desk, lightAngle: sc.lightAngle, strokes: sc.strokes,
            frames: results, milliseconds: times)
    }

    /// Runs `seeds` concurrently (order preserved).
    static func runAll(_ seeds: [UInt64], condition: Condition) -> [ScenarioResult] {
        let box = ResultBox(count: seeds.count)
        DispatchQueue.concurrentPerform(iterations: seeds.count) { i in
            box.set(i, run(seed: seeds[i], condition: condition))
        }
        return box.values()
    }

    final class ResultBox: @unchecked Sendable {
        private var storage: [ScenarioResult?]
        private let lock = NSLock()
        init(count: Int) { storage = Array(repeating: nil, count: count) }
        func set(_ i: Int, _ r: ScenarioResult) {
            lock.lock()
            storage[i] = r
            lock.unlock()
        }
        func values() -> [ScenarioResult] { storage.compactMap { $0 } }
    }

    static func segments(_ flags: [Bool]) -> [Segment] {
        var out: [Segment] = []
        var start: Int?
        for (i, f) in flags.enumerated() {
            if f, start == nil { start = i }
            if !f, let s = start {
                out.append(Segment(start: s, end: i - 1))
                start = nil
            }
        }
        if let s = start { out.append(Segment(start: s, end: flags.count - 1)) }
        return out
    }

    struct Metrics: CustomStringConvertible {
        var f1 = 0.0
        var precision = 0.0
        var recall = 0.0
        var segmentAccuracy = 0.0
        var shortSegments = 0
        var downLatencies: [Int] = []
        var upLatencies: [Int] = []
        var meanDownLatency = 0.0
        var meanUpLatency = 0.0
        var p90DownLatency = 0
        var p90UpLatency = 0
        var missedStrokes = 0
        var meanMilliseconds = 0.0
        var maxMilliseconds = 0.0

        var description: String {
            String(
                format:
                    "F1 %.3f (P %.3f R %.3f) | segments ok %.0f%% | short segs %d | missed strokes %d | down lat mean %.2f p90 %d | up lat mean %.2f p90 %d | %.2f ms/frame (max %.1f)",
                f1, precision, recall, segmentAccuracy * 100, shortSegments, missedStrokes, meanDownLatency,
                p90DownLatency, meanUpLatency, p90UpLatency, meanMilliseconds, maxMilliseconds)
        }
    }

    static func metrics(_ results: [ScenarioResult]) -> Metrics {
        var tp = 0.0
        var fp = 0.0
        var fn = 0.0
        var m = Metrics()
        var segmentsOK = 0
        var allTimes: [Double] = []
        for r in results {
            let truth = r.frames.map(\.truth)
            let detected = r.frames.map(\.isDown)
            for (t, d) in zip(truth, detected) {
                if t && d { tp += 1 }
                if !t && d { fp += 1 }
                if t && !d { fn += 1 }
            }
            let trueSegs = segments(truth)
            let detSegs = segments(detected)
            if trueSegs.count == detSegs.count { segmentsOK += 1 }
            m.shortSegments += detSegs.filter { $0.length < 2 }.count
            for ts in trueSegs {
                let overlapping = detSegs.filter { $0.end >= ts.start && $0.start <= ts.end }
                guard let first = overlapping.first, let last = overlapping.last else {
                    m.missedStrokes += 1
                    continue
                }
                m.downLatencies.append(first.start - ts.start)
                m.upLatencies.append(last.end - ts.end)
            }
            allTimes += r.milliseconds
        }
        m.precision = tp / max(tp + fp, 1)
        m.recall = tp / max(tp + fn, 1)
        m.f1 = 2 * tp / max(2 * tp + fp + fn, 1)
        m.segmentAccuracy = Double(segmentsOK) / Double(max(results.count, 1))
        func mean(_ v: [Int]) -> Double { v.isEmpty ? 0 : Double(v.reduce(0, +)) / Double(v.count) }
        func p90(_ v: [Int]) -> Int { v.isEmpty ? 0 : v.sorted()[min(v.count - 1, v.count * 9 / 10)] }
        m.meanDownLatency = mean(m.downLatencies)
        m.meanUpLatency = mean(m.upLatencies)
        m.p90DownLatency = p90(m.downLatencies)
        m.p90UpLatency = p90(m.upLatencies)
        m.meanMilliseconds = allTimes.isEmpty ? 0 : allTimes.reduce(0, +) / Double(allTimes.count)
        m.maxMilliseconds = allTimes.max() ?? 0
        return m
    }

    /// Writes per-frame CSV rows (for offline analysis) when `CONTACT_EVAL_DUMP` names a file.
    static func dump(_ results: [ScenarioResult], tag: String) {
        guard let path = ProcessInfo.processInfo.environment["CONTACT_EVAL_DUMP"] else { return }
        let keys = ContactEstimator.signalKeys
        var text = "tag,seed,lift,desk,light,frame,height,truth,isDown,p," + keys.joined(separator: ",") + "\n"
        for r in results {
            for (i, f) in r.frames.enumerated() {
                let vals = keys.map { String(format: "%.4f", f.signals[$0] ?? .nan) }.joined(separator: ",")
                text += "\(tag),\(r.seed),\(String(format: "%.2f", r.lift)),\(r.desk),"
                text += "\(String(format: "%.2f", r.lightAngle)),\(i),\(String(format: "%.2f", f.height)),"
                text += "\(f.truth ? 1 : 0),\(f.isDown ? 1 : 0),\(String(format: "%.4f", f.probability)),\(vals)\n"
            }
        }
        let url = URL(fileURLWithPath: path + "-" + tag + ".csv")
        try? text.write(to: url, atomically: true, encoding: .utf8)
    }
}

// Expectations compare plain typed locals: CI's older compiler times out type-checking mixed-literal arithmetic.
@Suite struct ContactTests {
    /// The 30 scripted acceptance scenarios (set `CONTACT_SEED_OFFSET` to evaluate other seeds locally).
    static let seeds: [UInt64] = {
        let offset = UInt64(ProcessInfo.processInfo.environment["CONTACT_SEED_OFFSET"] ?? "0") ?? 0
        return (1...30).map { UInt64($0) + offset }
    }()

    static func evaluate(_ condition: ContactHarness.Condition, seeds: [UInt64] = seeds, tag: String)
        -> ContactHarness.Metrics
    {
        let results = ContactHarness.runAll(seeds, condition: condition)
        ContactHarness.dump(results, tag: tag)
        let m = ContactHarness.metrics(results)
        print("[contact] \(tag): \(m)")
        return m
    }

    // MARK: - Scripted writing scenarios

    @Test func visibleShadowScenariosMeetAcceptance() {
        let m = Self.evaluate(.init(shadowStrength: 0.4), tag: "shadow0.4")
        let f1: Double = m.f1
        let segments: Double = m.segmentAccuracy
        let down: Double = m.meanDownLatency
        let up: Double = m.meanUpLatency
        #expect(f1 >= 0.9)
        #expect(segments >= 0.9)
        #expect(m.shortSegments == 0)
        #expect(m.missedStrokes == 0)
        #expect(down <= 3)
        #expect(up <= 3)
    }

    /// Real Desk View light is dim with weak shadows: still usable (reported; slightly looser than at 0.4).
    @Test func weakShadowScenariosAreUsable() {
        let m = Self.evaluate(.init(shadowStrength: 0.15), tag: "shadow0.15")
        let f1: Double = m.f1
        let segments: Double = m.segmentAccuracy
        let down: Double = m.meanDownLatency
        let up: Double = m.meanUpLatency
        #expect(f1 >= 0.9)
        #expect(segments >= 0.6)
        #expect(m.shortSegments == 0)
        #expect(m.missedStrokes == 0)
        #expect(down <= 3)
        #expect(up <= 4)
    }

    /// Run the report-only sweeps (no shadow, shadow under the pen, wider lift range) with `CONTACT_EVAL=1`: they
    /// are too slow for the debug-mode CI gate and only document behavior.
    static let reportsEnabled = ProcessInfo.processInfo.environment["CONTACT_EVAL"] != nil

    /// No shadow at all: ink, hand scale and motion only (reported, no accuracy target).
    @Test(.enabled(if: reportsEnabled)) func noShadowScenariosAreReported() {
        let seeds = Array(Self.seeds.prefix(10))
        let m = Self.evaluate(.init(shadowStrength: 0), seeds: seeds, tag: "shadow0")
        let f1: Double = m.f1
        #expect(m.shortSegments == 0)
        #expect(f1 >= 0.5)
    }

    /// Light within 30° of the pen axis: the shadow hides under the pen and hand (reported, no accuracy target).
    @Test(.enabled(if: reportsEnabled)) func shadowUnderPenScenariosAreReported() {
        var condition = ContactHarness.Condition(shadowStrength: 0.4)
        condition.lightOffAxis = 0...30
        let seeds = Array(Self.seeds.prefix(10))
        let m = Self.evaluate(condition, seeds: seeds, tag: "hidden0.4")
        let f1: Double = m.f1
        #expect(m.shortSegments == 0)
        #expect(f1 >= 0.5)
    }

    /// Wider sweep for the PR report (lifts 3–15 mm, 60 seeds).
    @Test(.enabled(if: reportsEnabled)) func extendedEvaluation() {
        let seeds: [UInt64] = (1...60).map { UInt64($0) }
        for strength in [0.4, 0.15, 0] {
            var condition = ContactHarness.Condition(shadowStrength: strength)
            condition.liftRange = 3...15
            _ = Self.evaluate(condition, seeds: seeds, tag: "lift3-15_shadow\(strength)")
        }
    }

    // MARK: - Single scenes

    /// A static pen: hovering at a random height for 10 frames, then either touching or still hovering for 12.
    static func staticScene(seed: UInt64, touches: Bool) -> [ScenarioFrame] {
        var rng = SeededRandom(seed: seed &* 7919 &+ 3)
        let size = ContactHarness.size
        let tip = Vec2(0.3 + 0.3 * rng.nextUnit(), 0.3 + 0.25 * rng.nextUnit())
        let height = 4 + 11 * rng.nextUnit()
        let side = rng.nextUnit() < 0.5 ? -1.0 : 1.0
        let lightAngle = 0.95 + side * (40 + 100 * rng.nextUnit()) * Double.pi / 180
        let desks: [DeskTexture] = [.wood(seed: seed), .paper, .plain(gray: 130)]
        let desk = desks[Int(rng.nextUnit() * 3) % 3]
        let color = ContactHarness.penColors[Int(rng.nextUnit() * 5) % 5]
        return (0..<22).map { i in
            let h = i < 10 || !touches ? height : 0
            let persp = Scenarios.cameraHeightMM / (Scenarios.cameraHeightMM - h)
            var pen = PenSpec(tip: tip, height: h, length: 90 * persp, bodyWidth: 16 * persp)
            pen.bodyColor = color
            let hand = SyntheticHand.penGripPlacement(for: pen, scale: Scenarios.handScale * persp, imageSize: size)
            let light = LightSpec(direction: Vec2(cos(lightAngle), sin(lightAngle)), shadowStrength: 0.4)
            let spec = SceneSpec(desk: desk, light: light, pen: pen, hands: [hand], seed: seed &+ UInt64(i))
            return ScenarioFrame(timestamp: Double(i) / 30, spec: spec, penTouching: h <= 0)
        }
    }

    @Test(arguments: 0..<6)
    func randomSingleScenesTouchOrHover(index: Int) {
        for touches in [true, false] {
            let frames = Self.staticScene(seed: UInt64(100 + index), touches: touches)
            var estimator = ContactEstimator()
            var rng = SeededRandom(seed: UInt64(index))
            var states: [Bool] = []
            for f in frames {
                let r = SceneRenderer.render(f.spec)
                let noisy = r.trueTip.map { $0 + ContactHarness.gaussianVec(&rng, 2) / ContactHarness.size }
                let tip = noisy.map {
                    PenTipEstimate(
                        position: $0, confidence: 0.9, source: .imageTrace, axis: f.spec.pen?.axis, handIndex: 0)
                }
                let input = FrameInput(timestamp: f.timestamp, image: r.image, hands: r.hands)
                states.append(estimator.update(input, tip: tip).isDown)
            }
            let hoverDown = states.prefix(10).contains(true)
            #expect(!hoverDown, "seed \(index) went down while hovering")
            if touches {
                // Down within 3 frames of touching and on at least half of the static (jittery-tip) contact frames.
                let wentDown = states[10...13].contains(true)
                let downFrames: Int = states.suffix(from: 10).filter { $0 }.count
                #expect(wentDown, "seed \(index) touching: \(states)")
                #expect(downFrames >= 6, "seed \(index) touching: \(states)")
            } else {
                let anyDown = states.contains(true)
                #expect(!anyDown, "seed \(index) hovering: \(states)")
            }
        }
    }

    // MARK: - State, determinism, API

    /// Rendered inputs (with ground-truth tips) for the first `count` frames of scenario `seed`.
    static func inputs(seed: UInt64, count: Int) -> [(FrameInput, PenTipEstimate?)] {
        let sc = ContactHarness.scenario(seed: seed, condition: .init(shadowStrength: 0.4))
        return sc.frames.prefix(count).map { f in
            let r = SceneRenderer.render(f.spec)
            let tip = r.trueTip.map {
                PenTipEstimate(position: $0, confidence: 0.9, source: .imageTrace, axis: f.spec.pen?.axis, handIndex: 0)
            }
            return (FrameInput(timestamp: f.timestamp, image: r.image, hands: r.hands), tip)
        }
    }

    @Test func deterministicAndResetRestoresFreshState() {
        let frames = Self.inputs(seed: 5, count: 40)
        var a = ContactEstimator()
        var b = ContactEstimator()
        let first = frames.map { a.update($0.0, tip: $0.1) }
        let second = frames.map { b.update($0.0, tip: $0.1) }
        #expect(first == second)
        // After reset (background, learned light, baselines, trail, hysteresis) the estimator behaves like new.
        a.reset()
        let afterReset = frames.map { a.update($0.0, tip: $0.1) }
        #expect(afterReset == first)
        let downCount = first.filter(\.isDown).count
        #expect(downCount > 0)
    }

    @Test func missingTipReleasesAfterFramesToUpButToleratesOneDropout() {
        let frames = Self.inputs(seed: 2, count: 30)
        guard let touch = frames.indices.first(where: { $0 >= 12 }) else { return }
        var estimator = ContactEstimator()
        var down = false
        for f in frames.prefix(touch + 8) { down = estimator.update(f.0, tip: f.1).isDown }
        #expect(down)
        // One dropout: still down; the next frame with a tip keeps it down.
        let probe = frames[touch + 8]
        let afterOne = estimator.update(probe.0, tip: nil)
        #expect(afterOne.isDown)
        #expect(afterOne.probability == 0)
        let recovered = estimator.update(frames[touch + 9].0, tip: frames[touch + 9].1)
        #expect(recovered.isDown)
        // Two consecutive dropouts (framesToUp = 2): released.
        _ = estimator.update(probe.0, tip: nil)
        let afterTwo = estimator.update(probe.0, tip: nil)
        #expect(!afterTwo.isDown)
    }

    @Test func everySignalIsReported() {
        let frames = Self.inputs(seed: 4, count: 3)
        var estimator = ContactEstimator()
        var last = ContactEstimate.up
        for f in frames { last = estimator.update(f.0, tip: f.1) }
        for key in ContactEstimator.signalKeys {
            let value = last.signals[key]
            #expect(value != nil, "missing \(key)")
            let finite = value?.isFinite ?? false
            #expect(finite, "\(key) not finite")
        }
        for key in ContactEstimator.defaultWeights.keys where key != "bias" {
            #expect(last.signals[key] != nil, "weight without signal: \(key)")
        }
        let p: Double = last.probability
        #expect(p >= 0 && p <= 1)
    }

    @Test func parametersDefaultsAndCodable() throws {
        let p = ContactEstimator.Parameters()
        #expect(p.downThreshold == 0.6)
        #expect(p.upThreshold == 0.4)
        #expect(p.framesToDown == 2)
        #expect(p.framesToUp == 2)
        #expect(p.weights == ContactEstimator.defaultWeights)
        let data = try JSONEncoder().encode(p)
        let decoded = try JSONDecoder().decode(ContactEstimator.Parameters.self, from: data)
        #expect(decoded.weights == p.weights)
        #expect(decoded.downThreshold == p.downThreshold)
    }

    @Test func perFrameCostIsWithinBudget() {
        let frames = Self.inputs(seed: 3, count: 45)
        var estimator = ContactEstimator()
        var times: [Double] = []
        for f in frames {
            let start = DispatchTime.now().uptimeNanoseconds
            _ = estimator.update(f.0, tip: f.1)
            times.append(Double(DispatchTime.now().uptimeNanoseconds - start) / 1e6)
        }
        let mean: Double = times.reduce(0, +) / Double(times.count)
        let sorted = times.sorted()
        let p95: Double = sorted[sorted.count * 95 / 100]
        print(
            String(
                format: "[contact] per-frame cost: mean %.2f ms, p95 %.2f ms, max %.2f ms", mean, p95, sorted.last ?? 0)
        )
        let median: Double = sorted[sorted.count / 2]
        #if DEBUG
            #expect(median < 250)
        #else
            #expect(median <= 2)
        #endif
    }
}
