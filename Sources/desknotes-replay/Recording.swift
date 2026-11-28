import DeskNotesCapture
import DeskNotesCore
import Foundation

private struct LabelInterval: Codable {
    var start: Double
    var end: Double
}

func runRecordingCommand(_ options: ReplayOptions) throws {
    let dir = URL(fileURLWithPath: options.recordingDir!)
    let reader = try RecordingReader(directory: dir)
    var engine = makeEngine(makeStages(options))
    var acc = RunAccumulator()
    if let out = options.overlayDir {
        try FileManager.default.createDirectory(atPath: out, withIntermediateDirectories: true)
    }
    for (index, frame) in reader.enumerated() {
        let out = engine.process(frame)
        acc.add(timestamp: frame.timestamp, output: out)
        if let outDir = options.overlayDir, index % options.every == 0 {
            let url = URL(fileURLWithPath: outDir).appendingPathComponent(String(format: "%06d.png", index + 1))
            try writeOverlay(frame: frame, output: out, to: url)
        }
    }
    var m = acc.metrics()
    let frames = acc.frames
    let timestamps = acc.timestamps
    let contactDown = acc.contactDown
    let timings = acc.timings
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
    if options.json {
        printJSON(Report(mode: "recording", results: [result] + timingRows(timings)))
        return
    }
    print("recording \(dir.path): \(frames) frames")
    for key in m.keys.sorted() { print(String(format: "  %-20@ %.4f", key as NSString, m[key]!)) }
    print("")
    printTable(
        timingRows(timings), columns: [("mean_ms", "mean ms", 3), ("p95_ms", "p95 ms", 3), ("max_ms", "max ms", 3)])
    print("")
}
