import DeskNotesCapture
import DeskNotesCore
import Foundation

private struct LabelInterval: Codable {
    var start: Double
    var end: Double
}

private func roleName(_ role: HandRole) -> String {
    switch role {
    case .penGrip: "penGrip"
    case .pointing(let fingers): "pointing\(fingers.count)"
    case .idle: "idle"
    }
}

func runRecordingCommand(_ options: ReplayOptions) throws {
    let dir = URL(fileURLWithPath: options.recordingDir!)
    let reader = try RecordingReader(directory: dir)
    var engine = makeEngine(makeStages(options))
    var roleCounts: [String: Int] = [:]
    var timings: [String: [Double]] = [:]
    var timestamps: [Double] = []
    var contactDown: [Bool] = []
    var inkActive: [Bool] = []
    var tipFrames = 0
    var beganCount = 0
    var active = false
    var frames = 0
    if let out = options.overlayDir {
        try FileManager.default.createDirectory(atPath: out, withIntermediateDirectories: true)
    }
    for (index, frame) in reader.enumerated() {
        let out = engine.process(frame)
        frames += 1
        timestamps.append(frame.timestamp)
        for role in out.roles { roleCounts[roleName(role), default: 0] += 1 }
        if out.tip != nil { tipFrames += 1 }
        contactDown.append(out.contact.isDown)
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
        for (k, v) in out.timings { timings[k, default: []].append(v) }
        if let outDir = options.overlayDir, index % options.every == 0 {
            let url = URL(fileURLWithPath: outDir).appendingPathComponent(String(format: "%06d.png", index + 1))
            try writeOverlay(frame: frame, output: out, to: url)
        }
    }

    let total = Double(max(frames, 1))
    var m: [String: Double] = [
        "tip_detect": Double(tipFrames) / total,
        "contact_down_ratio": Double(contactDown.filter { $0 }.count) / total,
        "ink_segments": Double(beganCount),
        "flicker": Double(ReplayMetrics.flickerCount(inkActive)),
    ]
    let roleTotal = Double(max(roleCounts.values.reduce(0, +), 1))
    for (name, n) in roleCounts { m["role_\(name)"] = Double(n) / roleTotal }
    var notes: [String: String] = [:]
    if let labelPath = options.labels {
        let data = try Data(contentsOf: URL(fileURLWithPath: labelPath))
        let intervals = try JSONDecoder().decode([LabelInterval].self, from: data).map {
            (start: $0.start, end: $0.end)
        }
        let truth = ReplayMetrics.intervalFlags(timestamps: timestamps, intervals: intervals)
        let c = ReplayMetrics.confusion(predicted: contactDown, truth: truth)
        m["contact_p"] = c.precision
        m["contact_r"] = c.recall
        m["contact_f1"] = c.f1
        notes["labels"] = labelPath
    }
    let result = RunResult(name: dir.lastPathComponent, frames: frames, metrics: m, notes: notes)
    let stubs = makeStages(options).stubs
    if options.json {
        printJSON(Report(mode: "recording", stubs: stubs, results: [result] + timingRows(timings)))
        return
    }
    print("recording \(dir.path): \(frames) frames")
    for key in m.keys.sorted() { print(String(format: "  %-20@ %.4f", key as NSString, m[key]!)) }
    print("")
    printTable(
        timingRows(timings), columns: [("mean_ms", "mean ms", 3), ("p95_ms", "p95 ms", 3), ("max_ms", "max ms", 3)])
    print("")
    printStubs(stubs)
}
