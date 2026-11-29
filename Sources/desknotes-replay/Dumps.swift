import DeskNotesCore
import Foundation

/// Milliseconds of CPU time consumed by the calling thread (unaffected by preemption from other processes).
@Sendable func threadCPUMilliseconds() -> Double {
    Double(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)) / 1_000_000
}

/// Per-frame CSV for `--dump-timing`: every engine stage timing (wall or thread CPU, see `--cpu-time`), the
/// thread CPU time of the whole `TrackingEngine.process` call, and the hand-pose time when redetecting.
struct TimingDump {
    static let stages = ["roles", "tip", "contact", "ink", "gestures", "total"]
    private var text =
        "frame,t,hands," + TimingDump.stages.map { "\($0)_ms" }.joined(separator: ",")
        + ",process_cpu_ms,vision_ms\n"

    /// Records one frame.
    mutating func add(frame: Int, time: Double, hands: Int, output: TrackingOutput, processCPU: Double, vision: Double?)
    {
        let values = Self.stages.map { k in output.timings[k].map { String(format: "%.4f", $0) } ?? "" }
        let visionText = vision.map { String(format: "%.4f", $0) } ?? ""
        let head = "\(frame),\(String(format: "%.4f", time)),\(hands),"
        text += head + values.joined(separator: ",") + "," + String(format: "%.4f", processCPU) + ",\(visionText)\n"
    }

    /// Writes the CSV.
    func write(to path: String) throws {
        try text.write(toFile: path, atomically: true, encoding: .utf8)
    }
}

/// Per-frame text for `--dump-output`: everything the engine decided (roles, tip, contact with every signal, ink and
/// navigation events, smoothed desk tip) with round-trip exact doubles, so two runs can be diffed for bit-identical
/// tracking output. Timings are left out.
struct OutputDump {
    private var text = ""

    /// Records one frame.
    mutating func add(frame: Int, output out: TrackingOutput) {
        var line = "\(frame) roles=\(out.roles.map(roleName).joined(separator: ","))"
        if let tip = out.tip {
            let axis = tip.axis.map { "\($0.x),\($0.y)" } ?? "-"
            let hand = tip.handIndex.map(String.init) ?? "-"
            line += " tip=\(tip.position.x),\(tip.position.y) c=\(tip.confidence) s=\(tip.source.rawValue)"
            line += " axis=\(axis) hand=\(hand)"
        } else {
            line += " tip=-"
        }
        line += " down=\(out.contact.isDown) p=\(out.contact.probability)"
        for key in out.contact.signals.keys.sorted() { line += " \(key)=\(out.contact.signals[key]!)" }
        if let s = out.smoothedTipDesk { line += " desk=\(s.x),\(s.y)" }
        for e in out.ink { line += " ink=\(e)" }
        for e in out.navigation { line += " nav=\(e)" }
        text += line + "\n"
    }

    /// Writes the text file.
    func write(to path: String) throws {
        try text.write(toFile: path, atomically: true, encoding: .utf8)
    }
}
