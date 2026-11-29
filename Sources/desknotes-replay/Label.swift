import CoreGraphics
import DeskNotesCapture
import DeskNotesCore
import DeskNotesTestSupport
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// `label <dir>`: derives pen-down intervals and tip positions from ink onset and writes them as labels JSON
/// (default `<dir>/labels.json`). With `--dump <outdir>`, also writes `onsets.png` (reference frame, ink colored by
/// onset time) and one PNG per pen-down frame with that frame's new ink and labeled tip drawn.
func runLabelCommand(_ options: ReplayOptions) throws {
    if options.recordingDir == "synthetic" {
        runSyntheticLabelCommand(options)
        return
    }
    let dir = URL(fileURLWithPath: options.recordingDir!)
    let reader = try RecordingReader(directory: dir)

    // Pass 1: hand presence and frame-to-frame motion, to find the hand-free lead-in and tail.
    var handPresent: [Bool] = []
    var motion: [Double] = []
    var previous: LumaImage?
    for frame in reader {
        handPresent.append(!frame.hands.isEmpty)
        motion.append(previous.map { InkOnsetLabeler.meanAbsDifference(frame.luma, $0) } ?? 0)
        previous = frame.luma
    }
    let quiet = InkOnsetLabeler.quietFrames(handPresent: handPresent, motion: motion)
    guard !quiet.tail.isEmpty else {
        throw UsageError(message: "no hand-free, still frames at the end of the recording (need all ink visible)")
    }

    // Pass 2: per-pixel medians of the lead-in (blank page) and tail (all ink) frames.
    let lead = Set(quiet.lead)
    let tail = Set(quiet.tail)
    var leadImages: [BGRAImage] = []
    var tailImages: [BGRAImage] = []
    for (i, frame) in reader.enumerated() {
        if lead.contains(i) { leadImages.append(frame.image) }
        if tail.contains(i) { tailImages.append(frame.image) }
    }
    guard let reference = InkOnsetLabeler.median(tailImages) else {
        throw UsageError(message: "could not build the reference frame")
    }
    let blank = InkOnsetLabeler.median(leadImages)

    // Pass 3: observe every frame.
    var labeler = InkOnsetLabeler(reference: reference, blank: blank)
    for frame in reader { labeler.observe(frame.image, timestamp: frame.timestamp) }
    let result = labeler.finish()
    let out = options.labelsOut.map { URL(fileURLWithPath: $0) } ?? dir.appendingPathComponent("labels.json")
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
    try encoder.encode(result.labels).write(to: out)

    let summary = labelSummary(result)
    if options.json {
        let notes = ["labels": out.path, "lead_frames": "\(quiet.lead.count)", "tail_frames": "\(quiet.tail.count)"]
        printJSON(
            Report(
                mode: "label",
                results: [
                    RunResult(
                        name: dir.lastPathComponent, frames: result.timestamps.count, metrics: summary, notes: notes)
                ]))
    } else {
        print("label \(dir.path): \(result.timestamps.count) frames")
        print("  blank frames \(quiet.lead.count), reference frames \(quiet.tail.count)")
        for key in summary.keys.sorted() { print(String(format: "  %-20@ %.3f", key as NSString, summary[key]!)) }
        print("  wrote \(out.path)")
    }
    if let dumpDir = options.labelDumpDir {
        try dumpLabels(result, reader: reader, reference: reference, to: URL(fileURLWithPath: dumpDir))
    }
}

/// Interval count, pen-down seconds and pixel counts of a labeling run.
func labelSummary(_ result: InkOnsetResult) -> [String: Double] {
    let ts = result.timestamps
    let span: Double = ts.count > 1 ? ts[ts.count - 1] - ts[0] : 0
    let dt: Double = ts.count > 1 ? span / Double(ts.count - 1) : 0
    let downFrames = Double(result.down.filter { $0 }.count)
    var m: [String: Double] = [:]
    m["intervals"] = Double(result.labels.intervals.count)
    m["down_frames"] = downFrames
    m["down_seconds"] = downFrames * dt
    m["tips"] = Double(result.labels.tips.count)
    m["ink_pixels"] = Double(result.inkPixelCount)
    m["onset_pixels"] = Double(result.onsets.count)
    for (reason, count) in result.rejected { m["rejected_\(reason)"] = Double(count) }
    return m
}

private func dumpLabels(_ result: InkOnsetResult, reader: RecordingReader, reference: BGRAImage, to dir: URL) throws {
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let frames = max(result.timestamps.count - 1, 1)
    try writeAnnotated(reference, to: dir.appendingPathComponent("onsets.png")) { ctx in
        for o in result.onsets {
            let hue = Double(o.frame) / Double(frames)
            ctx.setFillColor(CGColor(red: hue, green: 0.2, blue: 1 - hue, alpha: 1))
            ctx.fill(CGRect(x: o.x, y: o.y, width: 1, height: 1))
        }
    }
    var byFrame: [Int: [InkPixelOnset]] = [:]
    for o in result.onsets { byFrame[o.frame, default: []].append(o) }
    for (i, frame) in reader.enumerated() where i < result.down.count && result.down[i] {
        let name = String(format: "%06d.png", i + 1)
        try writeAnnotated(frame.image, to: dir.appendingPathComponent(name)) { ctx in
            ctx.setFillColor(CGColor(red: 0, green: 1, blue: 0.2, alpha: 1))
            for o in byFrame[i] ?? [] { ctx.fill(CGRect(x: o.x, y: o.y, width: 1, height: 1)) }
            if let tip = result.tips[i] {
                ctx.setStrokeColor(CGColor(red: 1, green: 0.1, blue: 0.1, alpha: 1))
                ctx.setLineWidth(1.5)
                ctx.strokeEllipse(in: CGRect(x: tip.x - 6, y: tip.y - 6, width: 12, height: 12))
            }
        }
    }
}

/// Draws `image` into a context with top-left pixel coordinates, lets `draw` annotate it, and writes a PNG.
private func writeAnnotated(_ image: BGRAImage, to url: URL, draw: (CGContext) -> Void) throws {
    guard let base = PixelBufferConversion.cgImage(from: image),
        let ctx = CGContext(
            data: nil, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue)
    else { throw RecordingError.imageEncodingFailed }
    let h = Double(image.height)
    ctx.draw(base, in: CGRect(x: 0, y: 0, width: Double(image.width), height: h))
    ctx.translateBy(x: 0, y: h)
    ctx.scaleBy(x: 1, y: -1)
    draw(ctx)
    guard let cg = ctx.makeImage(),
        let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil)
    else { throw RecordingError.imageEncodingFailed }
    CGImageDestinationAddImage(dest, cg, nil)
    guard CGImageDestinationFinalize(dest) else { throw RecordingError.imageEncodingFailed }
}

/// `label synthetic`: labels synthetic writing recordings (wood and paper desks, and the paper scene where the pen
/// and its shadow sit on fresh ink; `--seeds N`) and prints their accuracy against the renderer's ground truth,
/// including per-pixel onset errors in frames.
func runSyntheticLabelCommand(_ options: ReplayOptions) {
    var rows: [RunResult] = []
    for desk in ["wood", "paper", "occluded"] {
        for seed in 1...UInt64(options.seeds) {
            let frames: [ScenarioFrame]
            switch desk {
            case "wood": frames = InkOnsetScenario.frames(desk: .wood(seed: seed), seed: seed)
            case "paper": frames = InkOnsetScenario.frames(desk: .paper, seed: seed)
            default: frames = InkOnsetScenario.occludedFrames(seed: seed)
            }
            guard let s = InkOnsetScenario.score(frames) else { continue }
            var m: [String: Double] = [
                "contact_p": s.precision, "contact_r": s.recall, "contact_f1": s.f1,
                "intervals": Double(s.intervals), "tip_frames": Double(s.tipFrames),
            ]
            m["tip_err_median_px"] = s.tipMedian
            m["tip_err_p95_px"] = s.tipP95
            let absErrors = s.onsetErrors.map { Double(abs($0)) }
            m["onset_err_median"] = ReplayMetrics.percentile(absErrors, 0.5)
            m["onset_err_p90"] = ReplayMetrics.percentile(absErrors, 0.9)
            let within = Double(absErrors.filter { $0 <= 2 }.count)
            m["onset_within_2"] = absErrors.isEmpty ? 0 : within / Double(absErrors.count)
            rows.append(RunResult(name: "\(desk)-\(seed)", frames: frames.count, metrics: m))
        }
    }
    if options.json {
        printJSON(Report(mode: "label-synthetic", results: rows))
        return
    }
    printTable(
        rows,
        columns: [
            ("contact_p", "P", 3), ("contact_r", "R", 3), ("contact_f1", "F1", 3), ("intervals", "intervals", 0),
            ("tip_frames", "tips", 0), ("tip_err_median_px", "tip med px", 2), ("tip_err_p95_px", "tip p95 px", 2),
            ("onset_err_median", "onset med", 1), ("onset_err_p90", "onset p90", 1), ("onset_within_2", "onset<=2", 3),
        ])
}
