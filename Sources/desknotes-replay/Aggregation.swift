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
    /// Navigation totals (see `NavigationTotals`).
    var navigation = NavigationTotals()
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
        navigation.add(out.navigation)
        for (k, v) in out.timings { timings[k, default: []].append(v) }
    }

    /// The summary metrics (tip_detect, contact_down_ratio, ink_segments, flicker, contact_segments,
    /// contact_short_segments and ink_short_segments (runs < 5 frames), role_*).
    func metrics() -> [String: Double] {
        let total = Double(max(frames, 1))
        var m: [String: Double] = [
            "tip_detect": Double(tipFrames) / total,
            "contact_down_ratio": Double(contactDown.filter { $0 }.count) / total,
            "ink_segments": Double(beganCount),
            "flicker": Double(ReplayMetrics.flickerCount(inkActive)),
            "contact_segments": Double(ReplayMetrics.segments(contactDown).count),
            "contact_short_segments": Double(ReplayMetrics.flickerCount(contactDown, minLength: 5)),
            "ink_short_segments": Double(ReplayMetrics.flickerCount(inkActive, minLength: 5)),
        ]
        let roleTotal = Double(max(roleCounts.values.reduce(0, +), 1))
        for (name, n) in roleCounts { m["role_\(name)"] = Double(n) / roleTotal }
        m.merge(navigation.metrics(frames: frames)) { a, _ in a }
        return m
    }
}

/// Pan / zoom totals over a run, from the engine's navigation events (desk space).
struct NavigationTotals {
    /// Frames with at least one `.pan` / `.zoom` event.
    var panFrames = 0
    var zoomFrames = 0
    /// Frames during which a gesture was active (from its first `.pan`/`.zoom` up to its `.ended`).
    var activeFrames = 0
    /// Summed |delta| of all pans and the net pan vector (desk units).
    var panPath = 0.0
    var panNet = Vec2.zero
    /// Product of all zoom scales, and the smallest / largest running product.
    var zoomProduct = 1.0
    var zoomMin = 1.0
    var zoomMax = 1.0
    /// Completed gestures (`.ended` events).
    var gestures = 0
    private var active = false

    /// Folds one frame's navigation events in.
    mutating func add(_ events: [NavigationEvent]) {
        var pan = false
        var zoom = false
        let totals = ReplayMetrics.navigationTotals(events)
        panNet += totals.pan
        for e in events {
            switch e {
            case .pan(let delta):
                pan = true
                active = true
                panPath += delta.length
            case .zoom(let scale, _):
                zoom = true
                active = true
                zoomProduct *= scale
                zoomMin = min(zoomMin, zoomProduct)
                zoomMax = max(zoomMax, zoomProduct)
            case .ended:
                if active { gestures += 1 }
                active = false
            }
        }
        if pan { panFrames += 1 }
        if zoom { zoomFrames += 1 }
        if active || pan || zoom { activeFrames += 1 }
    }

    /// `nav_*` metrics: frame fractions, pan path / net length (desk units), zoom product / range, gesture count.
    func metrics(frames: Int) -> [String: Double] {
        let total = Double(max(frames, 1))
        return [
            "nav_pan_frames": Double(panFrames) / total,
            "nav_zoom_frames": Double(zoomFrames) / total,
            "nav_active_frames": Double(activeFrames) / total,
            "nav_pan_path": panPath,
            "nav_pan_net": panNet.length,
            "nav_zoom_product": zoomProduct,
            "nav_zoom_min": zoomMin,
            "nav_zoom_max": zoomMax,
            "nav_gestures": Double(gestures),
        ]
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
