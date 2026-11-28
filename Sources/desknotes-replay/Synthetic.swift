import DeskNotesCore
import DeskNotesTestSupport
import Foundation

/// A scenario's frames plus the navigation ground truth (when it has any).
struct ScenarioRun {
    var frames: [ScenarioFrame]
    var truePan: Vec2?
    var trueZoom: Double?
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
            frames: Scenarios.writingStrokes(strokes: strokes, fps: 30, liftHeightMM: 8, seed: seed))
    case "pan":
        let from = Vec2(0.30, 0.50)
        let to = Vec2(0.65, 0.50)
        return ScenarioRun(
            frames: Scenarios.onePointerPan(from: from, to: to, frames: 45, fps: 30, seed: seed), truePan: to - from)
    default:
        let start = 0.15
        let end = 0.40
        return ScenarioRun(
            frames: Scenarios.twoFingerPinch(
                center: Vec2(0.5, 0.45), startSpread: start, endSpread: end, frames: 45, fps: 30, seed: seed),
            trueZoom: end / start)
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
    var beganCount = 0
    var active = false
    for f in run.frames {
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
        m["began_lat"] = ReplayMetrics.mean(lat.began.map(Double.init))
        m["ended_lat"] = ReplayMetrics.mean(lat.ended.map(Double.init))
    }
    let totals = ReplayMetrics.navigationTotals(navigation)
    if let truth = run.truePan {
        m["pan_err_pct"] = 100 * (totals.pan - truth).length / truth.length
    }
    if let truth = run.trueZoom {
        m["zoom_err_pct"] = 100 * abs(totals.zoom / truth - 1)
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
            ("ended_lat", "endedLat", 1), ("pan_err_pct", "pan%", 1), ("zoom_err_pct", "zoom%", 1),
        ])
    print("")
    printTable(
        timingRows(timings), columns: [("mean_ms", "mean ms", 3), ("p95_ms", "p95 ms", 3), ("max_ms", "max ms", 3)])
    print("")
    printStubs(stubs)
}
