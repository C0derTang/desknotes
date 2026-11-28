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
    let detector = options.redetect ? HandPoseDetector() : nil
    var visionMs: [Double] = []
    var joints = JointConfidenceStats()
    for (index, recorded) in reader.enumerated() {
        var frame = recorded
        if let detector {
            let start = DispatchTime.now().uptimeNanoseconds
            frame.hands = try detector.detect(in: frame.image)
            visionMs.append(Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000)
        }
        joints.add(frame.hands)
        let out = engine.process(frame)
        acc.add(timestamp: frame.timestamp, output: out)
        if let outDir = options.overlayDir, index % options.every == 0 {
            let url = URL(fileURLWithPath: outDir).appendingPathComponent(String(format: "%06d.png", index + 1))
            try writeOverlay(frame: frame, output: out, to: url)
        }
    }
    var m = acc.metrics().merging(joints.metrics()) { a, _ in a }
    let frames = acc.frames
    let timestamps = acc.timestamps
    let contactDown = acc.contactDown
    let timings = acc.timings
    let visionRows = timingRows(["total": visionMs]).map {
        RunResult(name: "vision", frames: $0.frames, metrics: $0.metrics)
    }
    var notes: [String: String] = options.redetect ? ["hands": "redetected"] : [:]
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
        printJSON(Report(mode: "recording", results: [result] + timingRows(timings) + visionRows))
        return
    }
    print("recording \(dir.path): \(frames) frames")
    for key in m.keys.sorted() { print(String(format: "  %-20@ %.4f", key as NSString, m[key]!)) }
    print("")
    printTable(
        timingRows(timings) + visionRows,
        columns: [("mean_ms", "mean ms", 3), ("p95_ms", "p95 ms", 3), ("max_ms", "max ms", 3)])
    print("")
}

/// Per-joint Vision confidence over frames with a hand (the most confident hand of each frame).
struct JointConfidenceStats {
    static let joints: [HandJoint] = [.wrist, .thumbTip, .indexTip, .indexMCP]
    static let threshold: Float = 0.3
    private var frames = 0
    private var handFrames = 0
    private var sums: [HandJoint: Double] = [:]
    private var above: [HandJoint: Int] = [:]

    /// Folds one frame's hands in.
    mutating func add(_ hands: [HandObservation]) {
        frames += 1
        guard let best = hands.max(by: { $0.confidence < $1.confidence }) else { return }
        handFrames += 1
        for j in Self.joints {
            let c = best.joints[j]?.confidence ?? 0
            sums[j, default: 0] += Double(c)
            if c >= Self.threshold { above[j, default: 0] += 1 }
        }
    }

    /// `hand_frames` (fraction of frames with a hand), `conf_<joint>` (mean confidence) and `conf03_<joint>`
    /// (fraction of hand frames with confidence >= 0.3).
    func metrics() -> [String: Double] {
        var m = ["hand_frames": Double(handFrames) / Double(max(frames, 1))]
        let n = Double(max(handFrames, 1))
        for j in Self.joints {
            m["conf_\(j.rawValue)"] = (sums[j] ?? 0) / n
            m["conf03_\(j.rawValue)"] = Double(above[j] ?? 0) / n
        }
        return m
    }
}
