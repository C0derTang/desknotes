import Foundation

/// Per-frame pen-tracing state shared by the pen-grip check (`HandRoleClassifier` / `PenGripClassifier`) and the
/// pen-tip stage (`PenTipDetector`) of one engine, so a frame's pen is traced once and both stages agree on whether
/// skin-exit tracing applies.
///
/// - **Trace cache**: the classifier's trace of a hand is kept for the current frame (keyed by `FrameInput.timestamp`
///   and the hand's index); the tip stage reuses it when it passes its own motion gate. Entries of earlier frames
///   are dropped as soon as a new timestamp is seen.
/// - **Accepted tips**: the tip stage's last accepted tip per hand, which the grip check uses as its search prior and,
///   for a hand already holding a pen, as weak evidence when its own trace finds nothing.
/// - **Skin-exit switch**: skin tells the fingers from the pen only on a neutral desk (paper). The desk is judged on
///   a 16 × 12 grid relative to the scene's white point (the brightest cells, when they look like paper), so a warm
///   camera cast does not matter, and the decision is sticky: it turns on at a neutral fraction of
///   `onFraction`, off below `offFraction`, and is re-evaluated every `recheckInterval` seconds.
///
/// Deterministic (time comes from the frames). Not thread-safe: share one instance only between the stages of one
/// engine, which processes frames sequentially. Each stage creates its own context when none is passed.
public final class PenTraceContext {
    /// Neutral-cell fraction at or above which skin-exit tracing turns on.
    public static let onFraction = 0.2
    /// Neutral-cell fraction below which it turns off.
    public static let offFraction = 0.1
    /// Fraction deciding the very first frame.
    public static let initialFraction = 0.15
    /// Seconds between re-evaluations of the desk.
    public static let recheckInterval = 1.0

    private var cacheTime: TimeInterval?
    private var traces: [Int: PenTraceDetector.Result] = [:]
    private var neutralOn: Bool?
    private var acceptedTips: [Int: (position: Vec2, time: TimeInterval)] = [:]
    private var lastCheck: TimeInterval = 0

    /// Creates an empty context.
    public init() {}

    /// Forgets the cache and the skin-exit decision.
    public func reset() {
        cacheTime = nil
        traces.removeAll()
        neutralOn = nil
        acceptedTips.removeAll()
    }

    /// Whether skin-exit tracing applies to `frame` (desk neutral, sticky decision).
    public func skinExitApplies(_ frame: FrameInput) -> Bool {
        let t = frame.timestamp
        if let on = neutralOn, t >= lastCheck, t - lastCheck < Self.recheckInterval { return on }
        let fraction = Self.neutralFraction(frame.image)
        if let on = neutralOn {
            neutralOn = on ? fraction >= Self.offFraction : fraction >= Self.onFraction
        } else {
            neutralOn = fraction >= Self.initialFraction
        }
        lastCheck = t
        return neutralOn ?? false
    }

    /// Records the tip the tip stage accepted (traced, within its motion gate) for `handIndex` (image space).
    func recordAccepted(_ tip: Vec2, at time: TimeInterval, handIndex: Int) {
        acceptedTips[handIndex] = (tip, time)
    }

    /// The tip stage's accepted tip for `handIndex` from a frame before `time`, at most `maxAge` seconds old.
    func acceptedTip(before time: TimeInterval, handIndex: Int, maxAge: TimeInterval) -> Vec2? {
        guard let a = acceptedTips[handIndex], a.time < time, time - a.time <= maxAge else { return nil }
        return a.position
    }

    func cachedTrace(_ frame: FrameInput, handIndex: Int) -> PenTraceDetector.Result? {
        guard cacheTime == frame.timestamp else { return nil }
        return traces[handIndex]
    }

    func store(_ result: PenTraceDetector.Result?, _ frame: FrameInput, handIndex: Int) {
        if cacheTime != frame.timestamp {
            cacheTime = frame.timestamp
            traces.removeAll(keepingCapacity: true)
        }
        traces[handIndex] = result
    }

    /// Fraction of a 16 × 12 grid of 3 × 3-pixel cells whose white-balanced color is near-neutral (channel spread
    /// ≤ 12% of the brightest channel + 8). The white point is the mean of the brightest 10% of cells; it must look
    /// like paper (luma ≥ 100, spread ≤ 35%), else nothing counts as neutral (a wood desk's brightest cells are wood).
    static func neutralFraction(_ image: BGRAImage) -> Double {
        var cells: [SIMD3<Float>] = []
        cells.reserveCapacity(192)
        for j in 0..<12 {
            for i in 0..<16 {
                let cx = Int((Double(i) + 0.5) * Double(image.width) / 16)
                let cy = Int((Double(j) + 0.5) * Double(image.height) / 12)
                var sum = SIMD3<Float>.zero
                for dy in -1...1 {
                    for dx in -1...1 { sum += PenGeometry.color(image, at: Vec2(Double(cx + dx), Double(cy + dy))) }
                }
                cells.append(sum / 9)
            }
        }
        let byLuma = cells.sorted { PenGeometry.luma($0) > PenGeometry.luma($1) }
        let top = byLuma.prefix(max(1, byLuma.count / 10))
        let white = top.reduce(SIMD3<Float>.zero, +) / Float(top.count)
        guard PenGeometry.luma(white) >= 100, white.max() - white.min() <= 0.35 * white.max(), white.min() > 1 else {
            return 0
        }
        let gain = SIMD3<Float>(repeating: white.sum() / 3) / white
        var neutral = 0
        for c in cells {
            let b = c * gain
            if b.max() - b.min() <= 0.12 * b.max() + 8 { neutral += 1 }
        }
        return Double(neutral) / Double(cells.count)
    }
}
