import DeskNotesCapture
import DeskNotesCore
import Foundation

func runRecordingCommand(_ options: ReplayOptions) throws {
    // The app tracks on a user-interactive queue: time the replay at the same QoS (performance cores).
    pthread_set_qos_class_self_np(QOS_CLASS_USER_INTERACTIVE, 0)
    let dir = URL(fileURLWithPath: options.recordingDir!)
    let reader = try RecordingReader(directory: dir)
    let labels = try options.labels.map(loadLabels)
    // The app derives the pen stages' direction prior from the desk calibration (and maps to desk space with it):
    // so does the replay.
    let mapping = try loadCalibrationMapping(dir)
    var stages = makeStages(options, mapping: mapping)
    if options.oracleTips, let labels { stages.tip = OracleTipDetector(labels: labels, detector: stages.tip) }
    let oracle = options.oracleTips ? labels.map(OracleTipTrack.init) : nil
    var engine = makeEngine(stages, mapping: mapping, cpuTime: options.cpuTime)
    if options.inkCapture { engine.configuration.inkCapture = InkCapture.Configuration() }
    var canvas = CanvasReplay()
    var dump = SignalDump()
    var timingDump = TimingDump()
    var outputDump = OutputDump()
    var acc = RunAccumulator()
    var tips: [Vec2?] = []
    var imageSize = Vec2(960, 720)
    if let out = options.overlayDir {
        try FileManager.default.createDirectory(atPath: out, withIntermediateDirectories: true)
    }
    let detector = options.redetect ? HandPoseDetector() : nil
    var visionMs: [Double] = []
    var joints = JointConfidenceStats()
    for (index, recorded) in reader.enumerated() {
        var frame = recorded
        var frameVision: Double?
        if let detector {
            let start = DispatchTime.now().uptimeNanoseconds
            frame.hands = try detector.detect(in: frame.image)
            frameVision = Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000
            visionMs.append(frameVision!)
        }
        joints.add(frame.hands)
        let cpuStart = threadCPUMilliseconds()
        let out = engine.process(frame)
        let processCPU = threadCPUMilliseconds() - cpuStart
        if options.timingOut != nil {
            timingDump.add(
                frame: index, time: frame.timestamp, hands: frame.hands.count, output: out, processCPU: processCPU,
                vision: frameVision)
        }
        if options.outputOut != nil { outputDump.add(frame: index, output: out) }
        acc.add(timestamp: frame.timestamp, output: out)
        canvas.add(out)
        if let every = options.exportCanvasEvery, let snapDir = options.exportCanvasDir, (index + 1) % every == 0 {
            let name = String(format: "%06d.png", index + 1)
            try canvas.write(to: URL(fileURLWithPath: snapDir).appendingPathComponent(name).path, snapshot: true)
        }
        tips.append(out.tip.map { frame.toPixels($0.position) })
        if options.signalsOut != nil {
            dump.add(time: frame.timestamp, output: out, tip: tips.last!, oracle: oracle)
        }
        imageSize = frame.image.size
        if let outDir = options.overlayDir, index % options.every == 0 {
            let url = URL(fileURLWithPath: outDir).appendingPathComponent(String(format: "%06d.png", index + 1))
            try writeOverlay(frame: frame, output: out, to: url)
        }
    }
    canvas.finish()
    if let path = options.timingOut { try timingDump.write(to: path) }
    if let path = options.outputOut { try outputDump.write(to: path) }
    if let path = options.exportCanvas { try canvas.write(to: path) }
    var m = acc.metrics().merging(joints.metrics()) { a, _ in a }
    let frames = acc.frames
    let timestamps = acc.timestamps
    let contactDown = acc.contactDown
    let timings = acc.timings
    let visionRows = timingRows(["total": visionMs]).map {
        RunResult(name: "vision", frames: $0.frames, metrics: $0.metrics)
    }
    var notes: [String: String] = options.redetect ? ["hands": "redetected"] : [:]
    if let path = options.signalsOut {
        let truth = labels.map {
            ReplayMetrics.intervalFlags(timestamps: timestamps, intervals: $0.intervals.map { ($0.start, $0.end) })
        }
        try dump.write(to: path, truth: truth)
    }
    if let labelPath = options.labels, let labels {
        let scores = labelMetrics(
            labels, timestamps: timestamps, contactDown: contactDown, tips: tips,
            imageSize: imageSize, tolerance: options.labelTolerance)
        m.merge(scores) { _, new in new }
        notes["labels"] = labelPath
        if options.oracleTips { notes["tips"] = "oracle" }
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

/// The recording's `calibration.json` mapping (identity when the recording has none).
func loadCalibrationMapping(_ dir: URL) throws -> any DeskMapping {
    let url = dir.appendingPathComponent("calibration.json")
    guard FileManager.default.fileExists(atPath: url.path) else { return IdentityDeskMapping() }
    return try Calibration.decoded(from: Data(contentsOf: url)).makeMapping()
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
