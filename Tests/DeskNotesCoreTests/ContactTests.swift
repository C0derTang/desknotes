import DeskNotesTestSupport
import Foundation
import Testing

@testable import DeskNotesCore

/// Synthetic evaluation harness for `ContactEstimator`: seeded writing scenarios with varied desks, lights, pens
/// and lift heights; tips are ground truth + gaussian noise (σ = 2 px) or a detector-like error model, with occasional
/// dropouts; landmarks get Vision-like jitter.
enum ContactHarness {
    static let size = Vec2(960, 720)

    /// How tip estimates are derived from the ground truth.
    enum TipModel: Sendable {
        /// Isotropic gaussian noise (σ = `tipNoise` px).
        case groundTruth
        /// Like an image-trace detector: σ 4 px along the pen axis and 2 px across, plus (while the pen is lifted)
        /// 5 % outliers jumping 10–20 px toward the shadow's tip (the trace sliding onto the shadow, as observed with
        /// the #7 detector).
        case detectorLike
    }

    /// Stroke layout of a scenario.
    enum Layout: Sendable {
        /// Seeded random strokes.
        case random
        /// Three strokes whose in-air travel crosses the ink of the first one twice.
        case crossingInk
    }

    struct Condition: Sendable {
        var shadowStrength: Double
        var liftRange: ClosedRange<Double> = 5...15
        var tipNoise = 2.0
        var tipModel = TipModel.groundTruth
        var layout = Layout.random
        /// Auto-exposure drift: ambient ramps 1 → 1.15 → 1 → 0.85 → 1, 10 frames per ramp.
        var ambientRamp = false
        /// A real tip detector to run on the rendered frames instead of the error model (fresh instance per scenario).
        var detector: (@Sendable () -> any PenTipDetecting)?
        /// Probability of a single-frame tip dropout (never two in a row).
        var dropoutRate = 0.03
        /// Shadow direction relative to the pen axis (degrees, either side). Below ~30° the shadow falls under the
        /// pen and hand and is not visible.
        var lightOffAxis: ClosedRange<Double> = 35...145
        /// Closer to the real notebook recording: ruled paper sliding a few px under the hand, a big soft hand shadow
        /// (hand high above the page), stronger optical blur and 1.5× motion blur.
        var realPaper = false
        /// Every stroke's ink is on the page from the first frame: the pen retraces old ink (no fresh ink ever).
        var preInked = false
        /// Starting `ContactEstimator.shadowAgreement` (nil = the default).
        var initialShadowAgreement: Double?
        /// Tip estimates this many px past the nib along the pen axis (as the real detector often lands on the
        /// shadow or desk ahead of the nib), on top of the tip model's error, on a `tipOvershootRate` share of frames.
        var tipOvershoot = 0.0
        var tipOvershootRate = 0.7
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

    /// L-shaped first stroke, then two strokes whose starts lie across its horizontal leg (image space, jittered).
    static func crossingStrokes(_ rng: inout SeededRandom) -> [[Vec2]] {
        let o = Vec2(rng.nextUnit() - 0.5, rng.nextUnit() - 0.5) * 0.06
        let base: [[Vec2]] = [
            [Vec2(0.25, 0.45), Vec2(0.55, 0.45), Vec2(0.55, 0.6)],
            [Vec2(0.4, 0.3), Vec2(0.65, 0.32)],
            [Vec2(0.3, 0.62), Vec2(0.5, 0.66)],
        ]
        return base.map { $0.map { $0 + o } }
    }

    /// Ambient multiplier on frame `i` for the exposure-drift case: 1 → 1.15 → 1 → 0.85 → 1, 10 frames per ramp.
    static func ambientRamp(_ i: Int) -> Double {
        let phase = i % 40
        let t = Double(phase % 10) / 10
        switch phase / 10 {
        case 0: return 1 + 0.15 * t
        case 1: return 1.15 - 0.15 * t
        case 2: return 1 - 0.15 * t
        default: return 0.85 + 0.15 * t
        }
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
        var strokeList = strokes(&rng)
        if case .crossingInk = condition.layout { strokeList = crossingStrokes(&rng) }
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
            if condition.preInked { frames[i].spec.inkStrokes = strokeList }
            if condition.realPaper {
                let t = Double(i)
                frames[i].spec.desk = .ruledPaper(spacing: 24)
                frames[i].spec.deskOffset = Vec2(2.5 * sin(t / 9), 2 * sin(t / 13 + 1))
                frames[i].spec.handHeightMM = 45
                frames[i].spec.blurSigma = 1.6
                frames[i].spec.penMotion = frames[i].spec.penMotion * 1.5
            }
            let drift = condition.ambientRamp ? ambientRamp(i) : 1
            frames[i].spec.light = LightSpec(
                direction: Vec2(cos(lightAngle), sin(lightAngle)), shadowStrength: condition.shadowStrength,
                ambient: ambient * drift)
            frames[i].spec.pen?.bodyColor = color
        }
        return Scenario(
            frames: frames, lift: lift, desk: condition.realPaper ? "ruledPaper" : deskName, lightAngle: lightAngle,
            strokes: strokeList.count, rng: rng)
    }

    /// Runs one seeded scenario under `condition`.
    static func run(seed: UInt64, condition: Condition, parameters: ContactEstimator.Parameters = .init())
        -> ScenarioResult
    {
        var parameters = parameters
        // Local tuning hook: CONTACT_WEIGHTS="statePrior=0,inkTrail=2.5" overrides weights.
        for item in (ProcessInfo.processInfo.environment["CONTACT_WEIGHTS"] ?? "").split(separator: ",") {
            let kv = item.split(separator: "=")
            if kv.count == 2, let v = Double(kv[1]) { parameters.weights[String(kv[0])] = v }
        }
        let sc = scenario(seed: seed, condition: condition)
        var rng = sc.rng
        let frames = sc.frames
        var estimator = ContactEstimator(parameters: parameters)
        if let agreement = condition.initialShadowAgreement { estimator.shadowAgreement = agreement }
        var detector = condition.detector?()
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
            let input = rendered.frame(at: f.timestamp, hands: hands)
            var tip: PenTipEstimate?
            // Occasional isolated dropouts (consecutive ones release by design; see `consecutiveDropoutsRelease`).
            let drop = !droppedLast && rng.nextUnit() < condition.dropoutRate
            droppedLast = drop
            if detector != nil {
                tip = detector?.detect(input, handIndex: 0)
            } else if let t = rendered.trueTip, let pen = f.spec.pen, !drop {
                var errorPx = gaussianVec(&rng, condition.tipNoise)
                if case .detectorLike = condition.tipModel {
                    let axis = pen.axis
                    errorPx = axis * (4 * rng.nextGaussian()) + axis.perpendicular * (2 * rng.nextGaussian())
                    if pen.height > 0, rng.nextUnit() < 0.05, let shadow = rendered.trueTipShadow {
                        // The trace slides onto the shadow: toward the shadow's tip (10–20 px, or all the way).
                        let toShadow = (shadow - t) * size
                        let jump = min(toShadow.length, 10 + 10 * rng.nextUnit())
                        errorPx += toShadow.normalized * jump
                    }
                }
                if condition.tipOvershoot > 0, rng.nextUnit() < condition.tipOvershootRate {
                    errorPx -= pen.axis * condition.tipOvershoot
                }
                let noisy = t + errorPx / size
                let angle = pen.axisAngle + 0.03 * rng.nextGaussian()
                tip = PenTipEstimate(
                    position: noisy, confidence: 0.7 + 0.25 * rng.nextUnit(), source: .imageTrace,
                    axis: Vec2(cos(angle), sin(angle)), handIndex: 0)
            }
            let start = DispatchTime.now().uptimeNanoseconds
            let estimate = estimator.update(input, tip: tip)
            let elapsed = Double(DispatchTime.now().uptimeNanoseconds - start) / 1e6
            times.append(elapsed)
            var signals = estimate.signals
            // Which trace produced the tip (as the engine reports it).
            if let reporter = detector as? any PenTipSignalReporting {
                signals.merge(reporter.tipSignals) { current, _ in current }
            }
            if let t = tip?.position, let truth = rendered.trueTip, let pen = f.spec.pen {
                // Harness-only diagnostic: tip estimate error along the pen axis (px, + = toward the grip).
                signals["harnessTipErrorAxial"] = ((t - truth) * size).dot(pen.axis)
                signals["harnessTipErrorPerp"] = ((t - truth) * size).dot(pen.axis.perpendicular)
                if let a = tip?.axis { signals["harnessAxisError"] = asin(min(max(a.cross(pen.axis), -1), 1)) }
            }
            results.append(
                FrameResult(
                    truth: f.penTouching, isDown: estimate.isDown, probability: estimate.probability,
                    signals: signals, height: f.spec.pen?.height ?? 0))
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
        /// Detected down-segments shorter than 5 frames.
        var shortSegments = 0
        /// Detected down-segments overlapping no true stroke (pen-down in the air).
        var falseSegments = 0
        var downLatencies: [Int] = []
        var upLatencies: [Int] = []
        var meanDownLatency = 0.0
        var meanUpLatency = 0.0
        var p90DownLatency = 0
        var p90UpLatency = 0
        var missedStrokes = 0
        /// Missed strokes other than each scenario's first one.
        var missedAfterFirst = 0
        var meanMilliseconds = 0.0
        var maxMilliseconds = 0.0

        var description: String {
            String(
                format:
                    "F1 %.3f (P %.3f R %.3f) | segments ok %.0f%% | false segs %d | short(<5) segs %d | missed strokes %d (%d after the first) | down lat mean %.2f p90 %d | up lat mean %.2f p90 %d | %.2f ms/frame (max %.1f)",
                f1, precision, recall, segmentAccuracy * 100, falseSegments, shortSegments, missedStrokes,
                missedAfterFirst, meanDownLatency,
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
            m.shortSegments += detSegs.filter { $0.length < 5 }.count
            m.falseSegments +=
                detSegs.filter { d in !trueSegs.contains { $0.end >= d.start && $0.start <= d.end } }.count
            for (k, ts) in trueSegs.enumerated() {
                let overlapping = detSegs.filter { $0.end >= ts.start && $0.start <= ts.end }
                guard let first = overlapping.first, let last = overlapping.last else {
                    m.missedStrokes += 1
                    if k > 0 { m.missedAfterFirst += 1 }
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
        let keys = ContactEstimator.signalKeys + ["harnessTipErrorAxial", "harnessTipErrorPerp", "harnessAxisError"]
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
    /// Run the report-only sweeps (no shadow, shadow under the pen, wider lift range) and the full 30 scenarios in
    /// debug builds with `CONTACT_EVAL=1`.
    static let reportsEnabled = ProcessInfo.processInfo.environment["CONTACT_EVAL"] != nil

    /// The scripted acceptance scenarios: 30 in release builds (or with `CONTACT_EVAL=1`), the first 10 in debug
    /// builds to keep the CI gate fast (most tests take fewer, see `scenarioSeeds(debug:)`). `CONTACT_SEED_OFFSET` evaluates
    /// other seeds locally.
    static let seeds: [UInt64] = {
        let offset = UInt64(ProcessInfo.processInfo.environment["CONTACT_SEED_OFFSET"] ?? "0") ?? 0
        #if DEBUG
            let count = reportsEnabled ? 30 : 10
        #else
            let count = 30
        #endif
        return (1...count).map { UInt64($0) + offset }
    }()

    /// A test's scenarios: all of `seeds` in release builds (and with `CONTACT_EVAL=1`), the first `debugCount` in
    /// debug builds, where each scenario costs seconds of CI time (the release sweep holds the same expectations over
    /// all 30).
    static func scenarioSeeds(debug debugCount: Int) -> [UInt64] {
        #if DEBUG
            return Array(seeds.prefix(reportsEnabled ? 30 : debugCount))
        #else
            return seeds
        #endif
    }

    static func evaluate(_ condition: ContactHarness.Condition, seeds: [UInt64] = seeds, tag: String)
        -> ContactHarness.Metrics
    {
        let results = ContactHarness.runAll(seeds, condition: condition)
        ContactHarness.dump(results, tag: tag)
        let m = ContactHarness.metrics(results)
        print("[contact] \(tag) (\(seeds.count) scenarios): \(m)")
        return m
    }

    // MARK: - Scripted writing scenarios

    @Test func visibleShadowScenariosMeetAcceptance() {
        let m = Self.evaluate(.init(shadowStrength: 0.4), seeds: Self.scenarioSeeds(debug: 4), tag: "shadow0.4")
        let f1: Double = m.f1
        let segments: Double = m.segmentAccuracy
        let down: Double = m.meanDownLatency
        let up: Double = m.meanUpLatency
        #expect(f1 >= 0.9)
        #expect(segments >= 0.9)
        #expect(m.falseSegments == 0)
        #expect(m.shortSegments == 0)
        #expect(m.missedStrokes == 0)
        #expect(down <= 3)
        // Release latency is bounded by physics on low lifts (5 mm: 1.9 / 3.75 / 5.6 px gap over the first lifted
        // frames); see the PR for the per-lift breakdown.
        #expect(up <= 3.5)
    }

    /// Real Desk View light is dim with weak shadows: still usable (slightly looser than at 0.4).
    @Test func weakShadowScenariosAreUsable() {
        let seeds = Self.scenarioSeeds(debug: 2)
        let m = Self.evaluate(.init(shadowStrength: 0.15), seeds: seeds, tag: "shadow0.15")
        let f1: Double = m.f1
        let segments: Double = m.segmentAccuracy
        let down: Double = m.meanDownLatency
        let up: Double = m.meanUpLatency
        let falseBound = max(1, seeds.count / 10)
        #expect(f1 >= 0.88)
        #expect(segments >= 0.6)
        #expect(m.falseSegments <= falseBound)
        #expect(m.missedStrokes == 0)
        #expect(down <= 3)
        #expect(up <= 4)
    }

    /// Tips with a detector-like error model (σ 4 px along the axis, 5 % in-air outliers onto the shadow).
    @Test func detectorLikeTipErrorsDoNotWriteInTheAir() {
        var condition = ContactHarness.Condition(shadowStrength: 0.4)
        condition.tipModel = .detectorLike
        let seeds = Self.scenarioSeeds(debug: 2)
        let m = Self.evaluate(condition, seeds: seeds, tag: "detectorLike0.4")
        let f1: Double = m.f1
        let up: Double = m.meanUpLatency
        #expect(f1 >= 0.88)
        #expect(m.falseSegments == 0)
        #expect(m.missedStrokes == 0)
        #expect(up <= 4)
    }

    /// Auto-exposure drift (±15 % over 10 frames) and in-air travel across earlier ink must not start strokes.
    @Test func exposureDriftAndHoverOverInkDoNotWrite() {
        var drift = ContactHarness.Condition(shadowStrength: 0.4)
        drift.ambientRamp = true
        #if DEBUG
            let seeds = Array(Self.seeds.prefix(Self.reportsEnabled ? 8 : 1))
            // Seed 7 (crossing ink): a stroke written over old ink whose trail reads clean, then ink uncovered at the lift.
            let crossingSeeds: [UInt64] = Self.reportsEnabled ? seeds : [1, 2, 7]
        #else
            let seeds = Array(Self.seeds.prefix(8))
            let crossingSeeds = seeds
        #endif
        let d = Self.evaluate(drift, seeds: seeds, tag: "ambientRamp0.4")
        var crossing = ContactHarness.Condition(shadowStrength: 0.4)
        crossing.layout = .crossingInk
        let c = Self.evaluate(crossing, seeds: crossingSeeds, tag: "crossingInk0.4")
        let driftF1: Double = d.f1
        let crossingSegments: Double = c.segmentAccuracy
        let crossingUp: Double = c.meanUpLatency
        #if DEBUG
            // Seeds 2 and 7 are the slowest releases of the eight (an unobservable shadow while the lift uncovers fresh
            // ink): their mean is held to a correspondingly looser bound.
            let crossingUpBound = Self.reportsEnabled ? 4.0 : 5.5
        #else
            let crossingUpBound = 4.0
        #endif
        #expect(driftF1 >= 0.88)
        #expect(d.falseSegments == 0)
        #expect(c.falseSegments == 0)
        #expect(crossingSegments >= 0.75)
        // A lift over crossing ink releases within 4 frames on average (was 4.2, with a 10-frame hover tail on seed 7).
        #expect(crossingUp <= crossingUpBound)
    }

    /// Ruled paper sliding under the hand (±2.5 px), a big soft hand shadow, heavy blur: the rules and the sliding
    /// page must not read as fresh ink, and fresh ink must still be found.
    @Test func ruledSlidingPaperScenariosAreUsable() {
        var condition = ContactHarness.Condition(shadowStrength: 0.4)
        condition.realPaper = true
        let seeds = Self.scenarioSeeds(debug: 1)
        let m = Self.evaluate(condition, seeds: seeds, tag: "realPaper0.4")
        let f1: Double = m.f1
        let up: Double = m.meanUpLatency
        #expect(f1 >= 0.88)
        #expect(m.falseSegments == 0)
        #expect(m.missedStrokes == 0)
        #expect(up <= 4)
    }

    /// The ink-onset signal on ruled, sliding paper: fresh ink shows up behind a writing pen, while the rules, the old
    /// ink and the sliding page barely register around a hovering one.
    @Test func inkOnsetSeesWritingButNotSlidingRules() {
        var condition = ContactHarness.Condition(shadowStrength: 0.4)
        condition.realPaper = true
        #if DEBUG
            let seeds: [UInt64] = Self.reportsEnabled ? [1, 2, 3] : [1]
        #else
            let seeds: [UInt64] = [1, 2, 3]
        #endif
        let results = ContactHarness.runAll(seeds, condition: condition)
        var writing: [Double] = []
        var hovering: [Double] = []
        for r in results {
            for f in r.frames {
                guard let n = f.signals["inkAppeared"] else { continue }
                if f.truth { writing.append(n) } else if f.height >= 3 { hovering.append(n) }
            }
        }
        let writingMean: Double = writing.reduce(0, +) / Double(max(writing.count, 1))
        let hoveringMean: Double = hovering.reduce(0, +) / Double(max(hovering.count, 1))
        print("[contact] inkAppeared per frame: writing \(writingMean), hovering ≥ 3 mm \(hoveringMean)")
        #expect(writingMean >= 5)
        #expect(hoveringMean <= 1)
    }

    /// Retracing old ink (no fresh ink at all): a trusted start finds the strokes (a trail over old ink is not read as
    /// clean desk), and a muted shadow (as after a stretch where it kept contradicting fresh ink) comes back — it ends
    /// trusted and, after each scenario's first stroke, misses at most one stroke more than a trusted start.
    @Test func mutedShadowRecoversWhenWritingOverOldInk() {
        var trusted = ContactHarness.Condition(shadowStrength: 0.4)
        trusted.preInked = true
        var muted = trusted
        muted.initialShadowAgreement = 0.2
        #if DEBUG
            let seeds = Array(Self.seeds.prefix(Self.reportsEnabled ? 30 : 1))
        #else
            let seeds = Self.seeds
        #endif
        let reference = Self.evaluate(trusted, seeds: seeds, tag: "trustedOverOldInk0.4")
        let results = ContactHarness.runAll(seeds, condition: muted)
        ContactHarness.dump(results, tag: "mutedOverOldInk0.4")
        let m = ContactHarness.metrics(results)
        print("[contact] mutedOverOldInk0.4 (\(seeds.count) scenarios): \(m)")
        let finalAgreement = results.compactMap { $0.frames.last(where: { $0.signals["shadowAgreement"] != nil }) }
            .map { $0.signals["shadowAgreement"] ?? 0 }
        let lowest: Double = finalAgreement.min() ?? 0
        let referenceF1: Double = reference.f1
        let missedLaterBound = reference.missedAfterFirst + 1
        let falseBound = reference.falseSegments + 1
        #expect(referenceF1 >= 0.88)
        #expect(reference.missedStrokes <= 1)
        #expect(reference.falseSegments == 0)
        #expect(lowest >= 0.6)
        #expect(m.missedAfterFirst <= missedLaterBound)
        #expect(m.falseSegments <= falseBound)
    }

    /// Tip estimates 16 px past the nib on 70 % of frames, beyond the largest along-axis correction (as on the real
    /// recording, where the detector often lands on the shadow or desk ahead of the nib and most tips are rejected): fresh
    /// ink is then looked for where the pen body begins rather than around the estimate, so writing is still found.
    @Test func overshootingTipsStillFindFreshInk() {
        var condition = ContactHarness.Condition(shadowStrength: 0.4)
        condition.tipOvershoot = 16
        #if DEBUG
            let seeds = Array(Self.seeds.prefix(Self.reportsEnabled ? 30 : 1))
        #else
            let seeds = Array(Self.seeds.prefix(10))
        #endif
        let m = Self.evaluate(condition, seeds: seeds, tag: "overshoot16")
        let recall: Double = m.recall
        // Release, 10 seeds: recall 0.68 (0.62 judging ink around the estimate), no missed stroke (1 without the probe).
        // Rejected tips that are not judged on ink break a streak toward going down (two decisive frames must be
        // adjacent), which costs recall here but keeps rejected frames from bridging a touch-down in the air. The two
        // false segments are 3-frame re-triggers just after a lift, as many as without the probe at the body start.
        #expect(recall >= 0.65)
        #expect(m.missedStrokes == 0)
        #expect(m.falseSegments <= 2)
    }

    /// Ink-onset bookkeeping: a pixel that appeared does not appear again while it stays ink, but once the page shows
    /// plain desk there (the page moved), new ink at the same place is detected again.
    @Test func inkOnsetDetectsInkAgainAfterThePageMoved() {
        let size = 200
        func luma(line: Bool) -> LumaImage {
            var image = LumaImage(width: size, height: size, fill: 200)
            if line {
                for y in 95...105 {
                    for x in 99...100 { image[x, y] = 60 }
                }
            }
            return image
        }
        var onset = InkOnsetSignal()
        var background = BackgroundModel()
        var roi = SmoothedROI()
        var mask = RegionMask()
        let rect = PixelRect(x0: 0, y0: 0, x1: size, y1: size)
        var frame = 0
        /// Runs `count` frames (line drawn or not) with the tip sweeping up and down 12 px right of the line.
        func run(_ count: Int, line: Bool) -> Int {
            var appeared = 0
            for _ in 0..<count {
                frame += 1
                let phase = frame % 8
                let offset: Double = phase < 4 ? Double(phase) * 4 : Double(8 - phase) * 4
                let tip = Vec2(112.5, 92.5 + offset)
                roi.compute(luma(line: line), rect: rect)
                mask.reset(to: rect)
                mask.markThinDark(roi, distance: 3, contrast: 0.28)
                let r = onset.update(
                    tip: tip, frame: frame, roi: roi, background: background, mask: mask, palm: 150)
                appeared += r.appeared
                background.update(
                    roi, mask: mask, imageWidth: size, imageHeight: size, blockingBits: RegionMask.body, frame: frame)
            }
            return appeared
        }
        _ = run(6, line: false)
        let first = run(3, line: true)
        let stillInk = run(3, line: true)
        _ = run(4, line: false)
        let again = run(3, line: true)
        #expect(first > 0)
        #expect(stillInk == 0)
        #expect(again > 0)
    }

    /// The real pen-tip detector (#7, default parameters) feeding the estimator over all seeds: release builds (or
    /// `CONTACT_EVAL=1`) only — too slow for the debug CI gate, which runs `realDetectorOnPaperInDebug` instead.
    static let realDetectorEnabled: Bool = {
        #if DEBUG
            return reportsEnabled
        #else
            return true
        #endif
    }()

    /// The default detector. Its skin-exit trace (#61: on a neutral desk the pen must emerge from the fingers) finds no
    /// pen on this harness's grip, which lays the pen on top of the fingers, so on paper and bright plain desks it runs
    /// its fallback trace (#67).
    static func defaultDetector() -> any PenTipDetecting { PenTipDetector() }

    /// With the default detector (seed 27: a white pen pushed away from the grip, whose body over its own trail used
    /// to read as clean desk, releasing early and re-triggering at the lift) no stroke is written in the air.
    @Test(.enabled(if: realDetectorEnabled)) func realDetectorVisibleShadowDoesNotWriteInTheAir() {
        var condition = ContactHarness.Condition(shadowStrength: 0.4)
        condition.detector = { Self.defaultDetector() }
        let m = Self.evaluate(condition, tag: "detector0.4")
        let f1: Double = m.f1
        #expect(m.falseSegments == 0)
        #expect(m.missedStrokes == 0)
        #expect(f1 >= 0.9)
    }

    @Test(.enabled(if: realDetectorEnabled)) func realDetectorWeakShadowMissesNoStroke() {
        var condition = ContactHarness.Condition(shadowStrength: 0.15)
        condition.detector = { Self.defaultDetector() }
        let m = Self.evaluate(condition, tag: "detector0.15")
        let f1: Double = m.f1
        let falseBound = max(1, Self.seeds.count / 10)
        #expect(m.missedStrokes == 0)
        #expect(m.falseSegments <= falseBound)
        #expect(f1 >= 0.88)
    }

    /// Debug-CI coverage of the default detector where its skin-exit mode applies: the first paper-desk scenario
    /// (seed 5; the release-only tests above cover all 30 seeds).
    @Test func realDetectorOnPaperInDebug() {
        let paper = (1...30).map { UInt64($0) }.filter {
            ContactHarness.scenario(seed: $0, condition: .init(shadowStrength: 0.4)).desk == "paper"
        }
        let seeds = Array(paper.prefix(1))
        var condition = ContactHarness.Condition(shadowStrength: 0.4)
        condition.detector = { Self.defaultDetector() }
        let results = ContactHarness.runAll(seeds, condition: condition)
        let m = ContactHarness.metrics(results)
        print("[contact] detectorPaper (\(seeds.count) scenarios \(seeds)): \(m)")
        var frames = 0
        var traced = 0
        for r in results {
            for f in r.frames {
                frames += 1
                let path = f.signals["tipPath"] ?? 0
                if path == Double(PenTipDetector.TipPath.skinExit.rawValue)
                    || path == Double(PenTipDetector.TipPath.fallback.rawValue)
                {
                    traced += 1
                }
            }
        }
        let tracedShare = Double(traced) / Double(max(frames, 1))
        let f1: Double = m.f1
        #expect(seeds == [5])
        #expect(tracedShare >= 0.85)
        #expect(m.missedStrokes == 0)
        #expect(m.falseSegments <= 1)
        #expect(f1 >= 0.85)
    }

    /// No shadow at all: ink, hand scale and motion only (reported, no accuracy target).
    @Test(.enabled(if: reportsEnabled)) func noShadowScenariosAreReported() {
        let seeds = Array(Self.seeds.prefix(10))
        let m = Self.evaluate(.init(shadowStrength: 0), seeds: seeds, tag: "shadow0")
        let f1: Double = m.f1
        #expect(f1 >= 0.5)
    }

    /// Light within 30° of the pen axis: the shadow hides under the pen and hand (reported, no accuracy target).
    @Test(.enabled(if: reportsEnabled)) func shadowUnderPenScenariosAreReported() {
        var condition = ContactHarness.Condition(shadowStrength: 0.4)
        condition.lightOffAxis = 0...30
        let seeds = Array(Self.seeds.prefix(10))
        let m = Self.evaluate(condition, seeds: seeds, tag: "hidden0.4")
        let f1: Double = m.f1
        #expect(f1 >= 0.5)
    }

    /// Wider sweep for the PR report (lifts 3–15 mm, 60 seeds, both tip models).
    @Test(.enabled(if: reportsEnabled)) func extendedEvaluation() {
        let seeds: [UInt64] = (1...60).map { UInt64($0) }
        for strength in [0.4, 0.15, 0] {
            var condition = ContactHarness.Condition(shadowStrength: strength)
            condition.liftRange = 3...15
            _ = Self.evaluate(condition, seeds: seeds, tag: "lift3-15_shadow\(strength)")
        }
        for strength in [0.4, 0.15] {
            var condition = ContactHarness.Condition(shadowStrength: strength)
            condition.tipModel = .detectorLike
            _ = Self.evaluate(condition, seeds: Array(seeds.suffix(30)), tag: "detectorLike_heldout_\(strength)")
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

    /// Static random scenes (6 seeds × touch / hover): a pen that only hovers never goes down; a touching pen goes
    /// down within 3 frames and stays down for most contact frames in most scenes (a static pen with a jittery tip
    /// gives the shadow fit no motion to average over, so one hard scene is tolerated).
    @Test func randomSingleScenesTouchOrHover() {
        var touchingOK = 0
        for index in 0..<6 {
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
                    let input = r.frame(at: f.timestamp)
                    states.append(estimator.update(input, tip: tip).isDown)
                }
                if touches {
                    let hoverDown = states.prefix(10).contains(true)
                    #expect(!hoverDown, "seed \(index) went down while hovering")
                    let wentDown = states[10...13].contains(true)
                    let downFrames: Int = states.suffix(from: 10).filter { $0 }.count
                    if wentDown && downFrames >= 9 { touchingOK += 1 }
                } else {
                    let anyDown = states.contains(true)
                    #expect(!anyDown, "seed \(index) hovering: \(states)")
                }
            }
        }
        #expect(touchingOK >= 5)
    }

    // MARK: - State, determinism, API

    /// Rendered inputs shared by the state/API tests (rendered once).
    static let sharedInputs = inputs(seed: 5, count: 45)

    /// Rendered inputs (with ground-truth tips) for the first `count` frames of scenario `seed`.
    static func inputs(seed: UInt64, count: Int) -> [(FrameInput, PenTipEstimate?)] {
        let sc = ContactHarness.scenario(seed: seed, condition: .init(shadowStrength: 0.4))
        return sc.frames.prefix(count).map { f in
            let r = SceneRenderer.render(f.spec)
            let tip = r.trueTip.map {
                PenTipEstimate(position: $0, confidence: 0.9, source: .imageTrace, axis: f.spec.pen?.axis, handIndex: 0)
            }
            return (r.frame(at: f.timestamp), tip)
        }
    }

    @Test func deterministicAndResetRestoresFreshState() {
        let frames = Self.sharedInputs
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
        let frames = Self.sharedInputs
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

    @Test func aRunOfRejectedTipsReleases() {
        let frames = Self.sharedInputs
        var estimator = ContactEstimator()
        var down = false
        for f in frames.prefix(22) { down = estimator.update(f.0, tip: f.1).isDown }
        #expect(down)
        // The tip estimate lands well off the pen (beside it on the desk) for consecutive frames.
        var states: [Bool] = []
        var rejected: [Double] = []
        for f in frames[22..<27] {
            guard var tip = f.1 else { continue }
            let axis = tip.axis ?? Vec2(0.6, 0.8)
            tip.position += axis.perpendicular * 30 / ContactHarness.size
            let e = estimator.update(f.0, tip: tip)
            states.append(e.isDown)
            rejected.append(e.signals["tipRejected"] ?? 0)
        }
        let allRejected = rejected.allSatisfy { $0 == 1 }
        #expect(allRejected, "\(rejected)")
        // Held for framesToUp (2) frames, then counted as missing tips: released after 2 × framesToUp.
        #expect(states == [true, true, true, false, false])
    }

    @Test func everySignalIsReported() {
        let frames = Array(Self.sharedInputs.prefix(3))
        var estimator = ContactEstimator()
        var last = ContactEstimate.up
        for f in frames { last = estimator.update(f.0, tip: f.1) }
        for key in ContactEstimator.signalKeys {
            let value = last.signals[key]
            #expect(value != nil, "missing \(key)")
            let finite = value?.isFinite ?? false
            #expect(finite, "\(key) not finite")
        }
        for key in last.signals.keys {
            #expect(ContactEstimator.signalKeys.contains(key), "undocumented signal \(key)")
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

    @Test func parametersDecodeLenientlyFromOlderSettings() throws {
        let json = Data(#"{"downThreshold": 0.7, "weights": {"shadowGap": 2}}"#.utf8)
        let p = try JSONDecoder().decode(ContactEstimator.Parameters.self, from: json)
        let down: Double = p.downThreshold
        let up: Double = p.upThreshold
        #expect(down == 0.7)
        #expect(up == 0.4)
        #expect(p.framesToUp == 2)
        #expect(p.weights["shadowGap"] == 2)
        #expect(p.weights["inkTrail"] == ContactEstimator.defaultWeights["inkTrail"])
        #expect(p.weights.count == ContactEstimator.defaultWeights.count)
    }

    @Test func hysteresisDebouncesAndCountsFramesSinceRelease() {
        var h = Hysteresis()
        func step(_ p: Double?) -> Bool { h.update(p, down: 0.6, up: 0.4, framesToDown: 2, framesToUp: 2) }
        #expect(!step(0.9))
        #expect(step(0.9))
        #expect(step(0.1))  // one low frame: still down
        #expect(step(nil))  // a dropout is neutral for the streak
        #expect(!step(0.1))  // second low frame: released
        #expect(h.framesSinceRelease == 0)
        _ = step(0.5)
        #expect(h.framesSinceRelease == 1)
        // Two missing frames release on their own.
        _ = step(0.9)
        _ = step(0.9)
        #expect(h.isDown)
        _ = step(nil)
        #expect(!step(nil))
        // While down, an ambiguous frame between the thresholds neither counts toward going up nor resets the streak;
        // a frame at or above the down threshold does.
        _ = step(0.9)
        _ = step(0.9)
        _ = step(0.9)
        #expect(step(0.1))
        #expect(step(0.5))
        #expect(!step(0.1))
        _ = step(0.9)
        _ = step(0.9)
        _ = step(0.9)
        #expect(step(0.1))
        #expect(step(0.7))
        #expect(step(0.1))
    }

    @Test func handScaleNeedsAllThreePalmJoints() {
        let hand = SyntheticHand.observation(
            (pose: .penGrip, anchor: Vec2(0.5, 0.7), rotation: 0.3, scale: 340), imageSize: ContactHarness.size)
        let full = HandScaleSignal.palmSize(hand, imageSize: ContactHarness.size)
        #expect(full != nil)
        var partial = hand
        partial.joints[.littleMCP] = nil
        let missing = HandScaleSignal.palmSize(partial, imageSize: ContactHarness.size)
        #expect(missing == nil)
    }

    @Test func tipJitterAloneIsNotALift() {
        var motion = MotionSignal()
        var rng = SeededRandom(seed: 11)
        var worst = 0.0
        for i in 0..<120 {
            // Slow writing motion plus detector-like jitter (σ 4 px along the axis, 2 px across).
            let axis = Vec2(0.6, 0.8)
            let jitter = axis * (4 * rng.nextGaussian()) + axis.perpendicular * (2 * rng.nextGaussian())
            let tip = Vec2(300 + 5 * Double(i), 300) + jitter
            let r = motion.update(tip: tip, time: Double(i) / 30, axis: axis, palm: 150)
            if i > 20 { worst = min(worst, r.evidence) }
        }
        #expect(worst > -0.3)
    }

    @Test func perFrameCostIsWithinBudget() {
        let frames = Self.sharedInputs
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
            let budget = 250.0
        #else
            let budget = 2.0
        #endif
        // Default ceiling is 5x the budget so machine load does not fail the gate; strict under DESKNOTES_PERF_STRICT=1.
        let ceiling = budget * 5
        #expect(median < ceiling)
        if ProcessInfo.processInfo.environment["DESKNOTES_PERF_STRICT"] == "1" {
            #expect(median <= budget)
        }
    }
}
