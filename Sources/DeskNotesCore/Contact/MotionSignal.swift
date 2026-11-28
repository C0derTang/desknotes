import Foundation

/// One frame's tip-motion reading.
struct MotionReading: Sendable, Equatable {
    /// Smoothed tip speed in palm sizes per second.
    var speed: Double = 0
    /// Change of (smoothed) tip displacement along the pen axis since the previous frame, palm sizes per frame.
    var axialJump: Double = 0
    /// Running jitter of that second difference (palm sizes per frame): the detector's own noise level.
    var jitter: Double = 0
    /// Evidence in [-1, 0]: negative for travel-fast motion or a sudden jump along the pen axis (a lift); slow motion
    /// is neutral (a pen can rest or move slowly both on and above the desk).
    var evidence: Double = 0
}

/// Tip speed and along-axis acceleration.
///
/// Works on a lightly smoothed tip (raw second differences of a jittery detector look like jumps) and only
/// signals an along-axis jump well above the running jitter of those second differences.
struct MotionSignal: Sendable {
    /// Speed (palm/s) at which the evidence crosses 0.
    static let neutralSpeed = 2.4
    /// Speed range over which the evidence falls from 0 to -1.
    static let speedScale = 1.6
    /// Minimum axial jump (palm/frame) for a lift.
    static let jumpThreshold = 0.06
    /// Jump threshold in units of the running jitter.
    static let jitterMultiple = 4.0

    private var smoothedTip: Vec2?
    private var lastTime: TimeInterval = 0
    private var lastStep: Vec2?
    private var speed = 0.0
    private var jitter = 0.0

    /// Forgets motion history.
    mutating func reset() { self = MotionSignal() }

    /// Updates with the tip (pixel space) at `time`; `axis` points from tip toward grip.
    mutating func update(tip: Vec2?, time: TimeInterval, axis: Vec2, palm: Double) -> MotionReading {
        guard let tip else {
            smoothedTip = nil
            lastStep = nil
            return MotionReading()
        }
        guard let previous = smoothedTip, time > lastTime else {
            smoothedTip = tip
            lastTime = time
            return MotionReading()
        }
        let current = previous + (tip - previous) * 0.6
        smoothedTip = current
        let dt = min(time - lastTime, 0.2)
        lastTime = time
        let p = max(palm, 1)
        let step = current - previous
        speed += 0.5 * (step.length / p / dt - speed)
        var r = MotionReading()
        r.speed = speed
        if let last = lastStep {
            r.axialJump = abs((step - last).dot(axis)) / p
            jitter += 0.1 * (min(r.axialJump, 3 * max(jitter, 0.005)) - jitter)
        }
        lastStep = step
        r.jitter = jitter
        let threshold = max(Self.jumpThreshold, Self.jitterMultiple * jitter)
        let speedTerm = min(max((Self.neutralSpeed - speed) / Self.speedScale, -1), 0)
        let jumpTerm = min(max((r.axialJump - threshold) / threshold, 0), 1)
        r.evidence = max(speedTerm - jumpTerm, -1)
        return r
    }
}
