import Foundation

/// Two-threshold, frame-debounced switch: goes down after `framesToDown` consecutive frames at or above
/// `downThreshold`, up after `framesToUp` frames below `upThreshold` with no frame at or above `downThreshold` in
/// between, and never before a down segment has lasted `minDown` frames. A down segment therefore lasts at least
/// `max(framesToUp, minDown)` frames — there is no single-frame flicker path.
///
/// While down, an ambiguous frame (between the two thresholds) neither counts toward going up nor resets the streak: a
/// lifting pen whose probability wavers around `upThreshold` releases on its second low frame instead of staying down
/// until two low frames happen to be adjacent.
///
/// Frames without a measurement (`nil`, e.g. the tip was not found) are neutral for an ongoing streak — a dropout
/// neither confirms nor refutes contact — but `framesToUp` consecutive missing frames release, and a missing frame
/// interrupts a streak toward going down.
struct Hysteresis: Sendable, Equatable {
    private(set) var isDown = false
    private(set) var streak = 0
    private(set) var missing = 0
    /// Frames since the last down → up switch (`Int.max / 2` before the first one).
    private(set) var framesSinceRelease = Int.max / 2
    /// Frames the current down segment has lasted (0 while up).
    private(set) var downFrames = 0

    /// Forgets state (up).
    mutating func reset() { self = Hysteresis() }

    /// Feeds one frame's probability (nil = no measurement) and returns the debounced state.
    mutating func update(
        _ probability: Double?, down: Double, up: Double, framesToDown: Int, framesToUp: Int, minDown: Int = 0
    ) -> Bool {
        if !isDown, framesSinceRelease < Int.max / 2 { framesSinceRelease += 1 }
        if isDown { downFrames += 1 }
        let mayRelease = downFrames > minDown
        guard let probability else {
            missing += 1
            if isDown {
                if missing >= max(framesToUp, 1), mayRelease { switchState() }
            } else {
                streak = 0
            }
            return isDown
        }
        missing = 0
        if isDown {
            if probability < up {
                streak += 1
            } else if probability >= down {
                streak = 0
            }
            if streak >= max(framesToUp, 1), mayRelease { switchState() }
        } else {
            streak = probability >= down ? streak + 1 : 0
            if streak >= max(framesToDown, 1) { switchState() }
        }
        return isDown
    }

    private mutating func switchState() {
        isDown.toggle()
        if !isDown { framesSinceRelease = 0 }
        downFrames = isDown ? 1 : 0
        streak = 0
        missing = 0
    }
}
