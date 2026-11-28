import Foundation

/// Two-threshold, frame-debounced switch: goes down after `framesToDown` consecutive frames at or above
/// `downThreshold`, up after `framesToUp` consecutive frames below `upThreshold`. A down segment therefore lasts
/// at least `framesToUp` frames — there is no single-frame flicker path.
///
/// Frames without a measurement (`nil`, e.g. the tip was not found) are neutral for an ongoing streak — a dropout
/// neither confirms nor refutes contact — but `framesToUp` consecutive missing frames release, and a missing frame
/// interrupts a streak toward going down.
struct Hysteresis: Sendable, Equatable {
    private(set) var isDown = false
    private(set) var streak = 0
    private(set) var missing = 0

    /// Forgets state (up).
    mutating func reset() { self = Hysteresis() }

    /// Feeds one frame's probability (nil = no measurement) and returns the debounced state.
    mutating func update(_ probability: Double?, down: Double, up: Double, framesToDown: Int, framesToUp: Int) -> Bool {
        guard let probability else {
            missing += 1
            if isDown {
                if missing >= max(framesToUp, 1) { switchState() }
            } else {
                streak = 0
            }
            return isDown
        }
        missing = 0
        if isDown {
            streak = probability < up ? streak + 1 : 0
            if streak >= max(framesToUp, 1) { switchState() }
        } else {
            streak = probability >= down ? streak + 1 : 0
            if streak >= max(framesToDown, 1) { switchState() }
        }
        return isDown
    }

    private mutating func switchState() {
        isDown.toggle()
        streak = 0
        missing = 0
    }
}
