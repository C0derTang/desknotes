import DeskNotesCore
import DeskNotesTestSupport
import Foundation

/// A scenario's frames. Pan/pinch kinds carry navigation truth derived from rendered landmarks at run time.
struct ScenarioRun {
    enum Kind { case writing, pan, pinch }
    var kind: Kind
    var frames: [ScenarioFrame]
}

/// Stationary frames before / after the motion so the recognizer can engage and finish (engageFrames = 4).
private let navigationLeadInFrames = 10
private let navigationTailFrames = 16

/// Holds the first/last frame's pose for `lead`/`tail` extra frames (new noise seeds, continuous timestamps).
private func padded(_ frames: [ScenarioFrame], lead: Int, tail: Int, fps: Double = 30) -> [ScenarioFrame] {
    guard let first = frames.first, let last = frames.last else { return frames }
    var out: [ScenarioFrame] = []
    func hold(_ f: ScenarioFrame) {
        var copy = f
        copy.spec.seed = f.spec.seed &+ UInt64(1000 + out.count)
        out.append(copy)
    }
    for _ in 0..<lead { hold(first) }
    out += frames
    for _ in 0..<tail { hold(last) }
    for i in out.indices { out[i].timestamp = Double(i) / fps }
    return out
}

func makeScenario(_ name: String, seed: UInt64) -> ScenarioRun {
    switch name {
    case "writing":
        let strokes: [[Vec2]] = [
            [Vec2(0.30, 0.30), Vec2(0.30, 0.50)],
            [Vec2(0.30, 0.50), Vec2(0.45, 0.50)],
            [Vec2(0.55, 0.30), Vec2(0.55, 0.50), Vec2(0.70, 0.40)],
        ]
        return ScenarioRun(
            kind: .writing, frames: Scenarios.writingStrokes(strokes: strokes, fps: 30, liftHeightMM: 8, seed: seed))
    case "pan":
        let motion = Scenarios.onePointerPan(
            from: Vec2(0.30, 0.50), to: Vec2(0.65, 0.50), frames: 45, fps: 30, seed: seed)
        return ScenarioRun(
            kind: .pan, frames: padded(motion, lead: navigationLeadInFrames, tail: navigationTailFrames))
    case "pinch":
        let motion = Scenarios.twoFingerPinch(
            center: Vec2(0.5, 0.45), startSpread: 0.15, endSpread: 0.40, frames: 45, fps: 30, seed: seed)
        return ScenarioRun(
            kind: .pinch, frames: padded(motion, lead: navigationLeadInFrames, tail: navigationTailFrames))
    default:
        fatalError("unknown scenario '\(name)'")
    }
}

/// Runs one scenario through the engine and compares against ground truth.
func runSynthetic(_ name: String, seed: UInt64, options: ReplayOptions, timings: inout [String: [Double]]) -> RunResult
{
    var run = makeScenario(name, seed: seed)
    if !options.shadow {
        for i in run.frames.indices { run.frames[i].spec.light.shadowStrength = 0 }
    }
    var engine = makeEngine(makeStages(options))
    let size = Vec2(Double(Scenarios.frameSize.width), Double(Scenarios.frameSize.height))
    var tipErrors: [Double?] = []
    var contactDown: [Bool] = []
    var inkActive: [Bool] = []
    var truthDown: [Bool] = []
    var navigation: [NavigationEvent] = []
    var firstNavigationFrame: Int?
    var panPositions: [Vec2] = []
    var fingerDistances: [Double] = []
    var beganCount = 0
    var active = false
    for (frameIndex, f) in run.frames.enumerated() {
        let scene = SceneRenderer.render(f.spec)
        let out = engine.process(FrameInput(timestamp: f.timestamp, image: scene.image, hands: scene.hands))
        if let truth = scene.trueTip {
            tipErrors.append(out.tip.map { (($0.position - truth) * size).length })
        }
        contactDown.append(out.contact.isDown)
        truthDown.append(f.penTouching)
        for e in out.ink {
            switch e {
            case .began:
                beganCount += 1
                active = true
            case .ended: active = false
            case .moved: break
            }
        }
        inkActive.append(active)
        navigation += out.navigation
        if firstNavigationFrame == nil, out.navigation.contains(where: { $0 != .ended }) {
            firstNavigationFrame = frameIndex
        }
        if let hand = scene.hands.first {
            if let p = hand.point(.indexTip, minConfidence: 0) { panPositions.append(p) }
            if let a = hand.point(.indexTip, minConfidence: 0), let b = hand.point(.middleTip, minConfidence: 0) {
                fingerDistances.append(((a - b) * size).length)
            }
        }
        for (k, v) in out.timings { timings[k, default: []].append(v) }
    }

    var m: [String: Double] = [:]
    if run.frames.contains(where: { $0.spec.pen != nil }) {
        let tip = ReplayMetrics.tipErrorStats(tipErrors)
        m["tip_median_px"] = tip.median
        m["tip_p95_px"] = tip.p95
        m["tip_detect"] = tip.detectionRate
        let c = ReplayMetrics.confusion(predicted: contactDown, truth: truthDown)
        m["contact_p"] = c.precision
        m["contact_r"] = c.recall
        m["contact_f1"] = c.f1
        let trueStrokes = Set(run.frames.compactMap(\.strokeIndex)).count
        m["stroke_err"] = Double(abs(beganCount - trueStrokes))
        m["flicker"] = Double(ReplayMetrics.flickerCount(inkActive))
        let lat = ReplayMetrics.latencies(predicted: inkActive, truth: truthDown)
        m["stroke_missed"] = Double(lat.missed)
        m["began_lat"] = ReplayMetrics.mean(lat.began.map(Double.init))
        m["ended_lat"] = ReplayMetrics.mean(lat.ended.map(Double.init))
    }
    let totals = ReplayMetrics.navigationTotals(navigation)
    // Truth comes from the rendered landmarks. The recognizer anchors on the frame before its first event, so
    // "post-engage" truth starts there; "total" counts all motion including the part the recognizer cannot see.
    let engage = max((firstNavigationFrame ?? run.frames.count) - 1, 0)
    if run.kind == .pan, let first = panPositions.first, let last = panPositions.last, engage < panPositions.count {
        let total = last - first
        let post = last - panPositions[engage]
        m["pan_err_pct"] = 100 * (totals.pan - total).length / max(total.length, 1e-9)
        m["pan_err_post_pct"] = 100 * (totals.pan - post).length / max(post.length, 1e-9)
    }
    if run.kind == .pinch, let first = fingerDistances.first, let last = fingerDistances.last,
        engage < fingerDistances.count
    {
        let total = last / first
        let post = last / fingerDistances[engage]
        m["zoom_err_pct"] = 100 * abs(totals.zoom / total - 1)
        m["zoom_err_post_pct"] = 100 * abs(totals.zoom / post - 1)
    }
    return RunResult(name: "\(name)#\(seed)", frames: run.frames.count, metrics: m)
}

func runSyntheticCommand(_ options: ReplayOptions) {
    var timings: [String: [Double]] = [:]
    var rows: [RunResult] = []
    for name in options.scenarios {
        for seed in 1...options.seeds {
            rows.append(runSynthetic(name, seed: UInt64(seed), options: options, timings: &timings))
        }
    }
    let stubs = makeStages(options).stubs
    if options.json {
        printJSON(Report(mode: "synthetic", stubs: stubs, results: rows + timingRows(timings)))
        return
    }
    printTable(
        rows,
        columns: [
            ("tip_median_px", "tipMed", 2), ("tip_p95_px", "tipP95", 2), ("tip_detect", "detect", 3),
            ("contact_p", "prec", 3), ("contact_r", "recall", 3), ("contact_f1", "f1", 3),
            ("stroke_err", "strokeErr", 0), ("flicker", "flicker", 0), ("began_lat", "beganLat", 1),
            ("ended_lat", "endedLat", 1), ("stroke_missed", "missed", 0), ("pan_err_pct", "pan%", 1),
            ("pan_err_post_pct", "panPost%", 1), ("zoom_err_pct", "zoom%", 1), ("zoom_err_post_pct", "zoomPost%", 1),
        ])
    print("")
    printTable(
        timingRows(timings), columns: [("mean_ms", "mean ms", 3), ("p95_ms", "p95 ms", 3), ("max_ms", "max ms", 3)])
    print("")
    print(
        "columns: tip*/detect = TrackingOutput.tip vs rendered truth; prec/recall/f1 = contact.isDown per frame;"
            + " strokeErr/flicker/beganLat/endedLat/missed = ink-derived (began..ended active state);"
            + " pan%/zoom% = all motion vs events, *Post% = from the engage frame on")
    printStubs(stubs)
}
