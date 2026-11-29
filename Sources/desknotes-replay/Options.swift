import Foundation

struct UsageError: Error { var message: String }

/// Parsed command line.
struct ReplayOptions {
    enum Command { case synthetic, recording, bench, record, live, label }

    var command: Command = .synthetic
    var scenarios: [String] = ["writing", "pan", "pinch"]
    var seeds = 1
    var shadow = true
    var json = false
    var recordingDir: String?
    var labels: String?
    var overlayDir: String?
    var every = 1
    var seconds: Double?
    var camera: String?
    var calibrationPath: String?
    var labelsOut: String?
    var labelDumpDir: String?
    var labelTolerance = 1
    var redetect = false
    var oracleTips = false
    var signalsOut: String?
    var exportCanvas: String?
    var exportCanvasEvery: Int?
    var exportCanvasDir: String?
    var inkCapture = false
    var timingOut: String?
    var outputOut: String?
    var cpuTime = false

    static let usage = """
        usage:
          desknotes-replay synthetic [--scenario writing|pan|pinch|all] [--seeds N] [--no-shadow] [--json]
          desknotes-replay recording <dir> [--labels labels.json [--label-tolerance K]]
                                           [--dump-overlay <outdir> --every K] [--json]
                                           [--redetect]  (re-run hand pose on the frame JPEGs, ignore hands.jsonl)
                                           [--oracle-tips]  (tips from --labels instead of the detector)
                                           [--dump-signals <file.csv>]  (per-frame contact signals)
                                           [--dump-timing <file.csv>]  (per-frame stage timings)
                                           [--dump-output <file.txt>]  (per-frame engine output, exact doubles)
                                           [--cpu-time]  (stage timings in thread CPU time, not wall time)
                                           [--export-canvas <file.png|file.svg>]  (final canvas, desk calibration applied)
                                           [--export-canvas-every K <dir>]  (PNG snapshot every K frames)
                                           [--ink-capture]  (export the ink the camera saw; tracked strokes it
                                             replaced are hidden, the rest drawn as light previews)
          desknotes-replay label <dir> [--out labels.json] [--dump <outdir>] [--json]  (ground truth from ink onset)
          desknotes-replay label synthetic [--seeds N] [--json]  (labeler accuracy on synthetic writing)
          desknotes-replay bench
          desknotes-replay record <dir> --seconds N [--camera <name-substring>]
          desknotes-replay live --seconds N [--camera <name-substring>] [--calibration <json>] [--json]
        labels.json: {"intervals": [{"start": t0, "end": t1}], "tips": [{"t": t, "x": nx, "y": ny}]}
          (recording timestamps, image-space tips) or a bare [{"start", "end"}] array.
          Label starts are the first new-ink frame (ink dated to when it was laid) minus 1, ends the last new-ink
          frame, tips are dated 1.2 frames before their ink was first seen clean. --label-tolerance K (default 1) ignores the K frames on each
          side of every labeled start/end when scoring contact; tips are compared at the same timestamp.
        """

    static func parse(_ args: [String]) throws -> ReplayOptions {
        var o = ReplayOptions()
        var rest = args[...]
        guard let name = rest.popFirst() else { throw UsageError(message: "missing command") }
        switch name {
        case "synthetic": o.command = .synthetic
        case "recording": o.command = .recording
        case "bench": o.command = .bench
        case "record": o.command = .record
        case "live": o.command = .live
        case "label": o.command = .label
        default: throw UsageError(message: "unknown command '\(name)'")
        }
        func value(_ flag: String) throws -> String {
            guard let v = rest.popFirst() else { throw UsageError(message: "\(flag) needs a value") }
            return v
        }
        while let arg = rest.popFirst() {
            switch arg {
            case "--scenario":
                let v = try value(arg)
                if v == "all" {
                    o.scenarios = ["writing", "pan", "pinch"]
                } else if ["writing", "pan", "pinch"].contains(v) {
                    o.scenarios = [v]
                } else {
                    throw UsageError(message: "unknown scenario '\(v)'")
                }
            case "--seeds":
                guard let n = Int(try value(arg)), n > 0 else { throw UsageError(message: "--seeds needs N > 0") }
                o.seeds = n
            case "--no-shadow": o.shadow = false
            case "--json": o.json = true
            case "--labels": o.labels = try value(arg)
            case "--out": o.labelsOut = try value(arg)
            case "--dump": o.labelDumpDir = try value(arg)
            case "--label-tolerance":
                guard let k = Int(try value(arg)), k >= 0 else {
                    throw UsageError(message: "--label-tolerance needs K >= 0")
                }
                o.labelTolerance = k
            case "--dump-overlay": o.overlayDir = try value(arg)
            case "--redetect": o.redetect = true
            case "--oracle-tips": o.oracleTips = true
            case "--dump-signals": o.signalsOut = try value(arg)
            case "--dump-timing": o.timingOut = try value(arg)
            case "--dump-output": o.outputOut = try value(arg)
            case "--cpu-time": o.cpuTime = true
            case "--export-canvas": o.exportCanvas = try value(arg)
            case "--ink-capture": o.inkCapture = true
            case "--export-canvas-every":
                guard let k = Int(try value(arg)), k > 0 else {
                    throw UsageError(message: "--export-canvas-every needs K > 0 and <dir>")
                }
                o.exportCanvasEvery = k
                o.exportCanvasDir = try value(arg)
            case "--seconds":
                guard let n = Double(try value(arg)), n > 0, n.isFinite else {
                    throw UsageError(message: "--seconds needs N > 0")
                }
                o.seconds = n
            case "--camera": o.camera = try value(arg)
            case "--calibration": o.calibrationPath = try value(arg)
            case "--every":
                guard let k = Int(try value(arg)), k > 0 else { throw UsageError(message: "--every needs K > 0") }
                o.every = k
            default:
                if [.recording, .record, .label].contains(o.command), o.recordingDir == nil, !arg.hasPrefix("--") {
                    o.recordingDir = arg
                } else {
                    throw UsageError(message: "unexpected argument '\(arg)'")
                }
            }
        }
        if o.command == .recording, o.recordingDir == nil { throw UsageError(message: "recording needs <dir>") }
        if o.oracleTips, o.labels == nil { throw UsageError(message: "--oracle-tips needs --labels") }
        if o.command == .record, o.recordingDir == nil { throw UsageError(message: "record needs <dir>") }
        if o.command == .label, o.recordingDir == nil { throw UsageError(message: "label needs <dir>") }
        if o.command == .record || o.command == .live, o.seconds == nil {
            throw UsageError(message: "\(name) needs --seconds N")
        }
        return o
    }
}
