import DeskNotesCore
import DeskNotesTestSupport
import Foundation

func runBenchCommand(_ options: ReplayOptions) {
    let run = makeScenario("writing", seed: 1)
    let inputs = run.frames.map { f -> FrameInput in
        let scene = SceneRenderer.render(f.spec)
        return FrameInput(timestamp: f.timestamp, image: scene.image, hands: scene.hands)
    }
    var engine = makeEngine(makeStages(options))
    var timings: [String: [Double]] = [:]
    for pass in 0..<3 {
        engine.reset()
        for input in inputs {
            var shifted = input
            shifted.timestamp += Double(pass) * 1000
            let out = engine.process(shifted)
            if pass > 0 { for (k, v) in out.timings { timings[k, default: []].append(v) } }
        }
    }
    let rows = timingRows(timings)
    let stubs = makeStages(options).stubs
    if options.json {
        printJSON(Report(mode: "bench", stubs: stubs, results: rows))
        return
    }
    print("per-stage timing, \(inputs.count) frames x 2 passes at 960x720 (budget: total < 8 ms, release build)")
    printTable(rows, columns: [("mean_ms", "mean ms", 3), ("p95_ms", "p95 ms", 3), ("max_ms", "max ms", 3)])
    printStubs(stubs)
}
