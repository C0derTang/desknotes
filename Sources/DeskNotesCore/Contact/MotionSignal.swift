import Foundation

/// One frame's tip-motion reading.
struct MotionReading: Sendable, Equatable {
    /// Smoothed tip speed in palm sizes per second.
    var speed: Double = 0
    /// Change of tip displacement along the pen axis since the previous frame, palm sizes per frame.
    var axialJump: Double = 0
    /// Evidence in [-1, 0]: negative for travel-fast motion or a sudden jump along the pen axis (a lift); slow motion
    /// is neutral (a pen can rest or move slowly both on and above the desk).
    var evidence: Double = 0
}

/// Tip speed and along-axis acceleration.
struct MotionSignal: Sendable {
    /// Speed (palm/s) at which the evidence crosses 0.
    static let neutralSpeed = 2.4
    /// Speed range over which the evidence falls from 0 to -1.
    static let speedScale = 1.6
    /// Axial jump (palm/frame) above which a lift is signalled.
    static let jumpThreshold = 0.06

    private var lastTip: Vec2?
    private var lastTime: TimeInterval = 0
    private var lastStep: Vec2?
    private var speed = 0.0

    /// Forgets motion history.
    mutating func reset() { self = MotionSignal() }

    /// Updates with the tip (pixel space) at `time`; `axis` points from tip toward grip.
    mutating func update(tip: Vec2?, time: TimeInterval, axis: Vec2, palm: Double) -> MotionReading {
        guard let tip else {
            lastTip = nil
            lastStep = nil
            return MotionReading()
        }
        defer {
            lastTip = tip
            lastTime = time
        }
        guard let previous = lastTip, time > lastTime else { return MotionReading() }
        let dt = min(time - lastTime, 0.2)
        let step = tip - previous
        let instant = step.length / max(palm, 1) / dt
        speed += 0.5 * (instant - speed)
        var r = MotionReading()
        r.speed = speed
        if let last = lastStep { r.axialJump = abs((step - last).dot(axis)) / max(palm, 1) }
        lastStep = step
        let speedTerm = min(max((Self.neutralSpeed - speed) / Self.speedScale, -1), 0)
        let jumpTerm = min(max((r.axialJump - Self.jumpThreshold) / Self.jumpThreshold, 0), 1)
        r.evidence = max(speedTerm - jumpTerm, -1)
        return r
    }
}
