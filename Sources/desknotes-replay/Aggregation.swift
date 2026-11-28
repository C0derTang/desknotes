import DeskNotesCore
import Foundation

func roleName(_ role: HandRole) -> String {
    switch role {
    case .penGrip: "penGrip"
    case .pointing(let fingers): "pointing\(fingers.count)"
    case .idle: "idle"
    }
}

/// Whole-run accumulator shared by `recording` and `live`: the same metrics come out of both.
struct RunAccumulator {
    var frames = 0
    var timestamps: [Double] = []
    var contactDown: [Bool] = []
    var inkActive: [Bool] = []
    var timings: [String: [Double]] = [:]
    var roleCounts: [String: Int] = [:]
    var tipFrames = 0
    var beganCount = 0
    private var active = false

    /// Folds one frame's output into the totals.
    mutating func add(timestamp: Double, output out: TrackingOutput) {
        frames += 1
        timestamps.append(timestamp)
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
    }

    /// The summary metrics (tip_detect, contact_down_ratio, ink_segments, flicker, role_*).
    func metrics() -> [String: Double] {
        let total = Double(max(frames, 1))
        var m: [String: Double] = [
            "tip_detect": Double(tipFrames) / total,
            "contact_down_ratio": Double(contactDown.filter { $0 }.count) / total,
            "ink_segments": Double(beganCount),
            "flicker": Double(ReplayMetrics.flickerCount(inkActive)),
        ]
        let roleTotal = Double(max(roleCounts.values.reduce(0, +), 1))
        for (name, n) in roleCounts { m["role_\(name)"] = Double(n) / roleTotal }
        return m
    }
}

/// Counts for one one-second window of a live run.
struct WindowStats: Equatable {
    var second: Int
    var frames = 0
    var roleCounts: [String: Int] = [:]
    var tipFrames = 0
    var downFrames = 0
    var inkBegan = 0
    var navigationEvents = 0

    /// One-line human summary.
    func line() -> String {
        let total = Double(max(frames, 1))
        let roles = roleCounts.keys.sorted().map { "\($0)=\(roleCounts[$0]!)" }.joined(separator: " ")
        return String(
            format: "t=%2ds frames=%2d tip=%3.0f%% down=%3.0f%% ink=%d nav=%d roles[%@]", second, frames,
            100 * Double(tipFrames) / total, 100 * Double(downFrames) / total, inkBegan, navigationEvents,
            (roles.isEmpty ? "-" : roles) as NSString)
    }
}

/// Buckets frames into one-second windows relative to the first frame's timestamp.
struct SecondAggregator {
    private var origin: Double?
    private var current: WindowStats?

    /// Adds a frame; returns the previous window when this frame starts a new second.
    mutating func add(timestamp: Double, output out: TrackingOutput) -> WindowStats? {
        let t0 = origin ?? timestamp
        origin = t0
        let second = max(0, Int((timestamp - t0).rounded(.down)))
        var finished: WindowStats?
        if let c = current, c.second != second {
            finished = c
            current = nil
        }
        var w = current ?? WindowStats(second: second)
        w.frames += 1
        for role in out.roles { w.roleCounts[roleName(role), default: 0] += 1 }
        if out.tip != nil { w.tipFrames += 1 }
        if out.contact.isDown { w.downFrames += 1 }
        for e in out.ink {
            if case .began = e { w.inkBegan += 1 }
        }
        w.navigationEvents += out.navigation.filter { $0 != .ended }.count
        current = w
        return finished
    }

    /// The final partial window, if any.
    mutating func flush() -> WindowStats? {
        defer { current = nil }
        return current
    }
}
