import Foundation

struct UsageError: Error { var message: String }

/// Parsed command line.
struct ReplayOptions {
    enum Command { case synthetic, recording, bench }

    var command: Command = .synthetic
    var scenarios: [String] = ["writing", "pan", "pinch"]
    var seeds = 1
    var shadow = true
    var json = false
    var recordingDir: String?
    var labels: String?
    var overlayDir: String?
    var every = 1

    static let usage = """
        usage:
          desknotes-replay synthetic [--scenario writing|pan|pinch|all] [--seeds N] [--no-shadow] [--json]
          desknotes-replay recording <dir> [--labels labels.json] [--dump-overlay <outdir> --every K] [--json]
          desknotes-replay bench
        labels.json: [{"start": t0, "end": t1}] pen-down intervals in the recording's own timestamps (seconds).
        """

    static func parse(_ args: [String]) throws -> ReplayOptions {
        var o = ReplayOptions()
        var rest = args[...]
        guard let name = rest.popFirst() else { throw UsageError(message: "missing command") }
        switch name {
        case "synthetic": o.command = .synthetic
        case "recording": o.command = .recording
        case "bench": o.command = .bench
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
            case "--dump-overlay": o.overlayDir = try value(arg)
            case "--every":
                guard let k = Int(try value(arg)), k > 0 else { throw UsageError(message: "--every needs K > 0") }
                o.every = k
            default:
                if o.command == .recording, o.recordingDir == nil, !arg.hasPrefix("--") {
                    o.recordingDir = arg
                } else {
                    throw UsageError(message: "unexpected argument '\(arg)'")
                }
            }
        }
        if o.command == .recording, o.recordingDir == nil { throw UsageError(message: "recording needs <dir>") }
        return o
    }
}
