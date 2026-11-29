import Foundation

/// Per-frame pen-tracing state shared by the pen-grip check (`HandRoleClassifier` / `PenGripClassifier`) and the
/// pen-tip stage (`PenTipDetector`) of one engine, so a frame's pen is traced once and both stages agree on whether
/// skin-exit tracing applies.
///
/// - **Trace cache**: the classifier's trace of a hand is kept for the current frame (keyed by `FrameInput.timestamp`
///   and the hand's index); the tip stage reuses it when it passes its own motion gate. Entries of earlier frames
///   are dropped as soon as a new timestamp is seen.
/// - **Accepted tips**: the tip stage's last accepted tips with the anchor of the hand they were traced for, which the
///   grip check uses as its search prior and, for a hand already holding a pen, as weak evidence when its own trace
///   finds nothing. A tip is only handed to a hand anchored near the one it was traced for (not matched by index), so
///   two hands swapping their order in `FrameInput.hands` cannot share a prior.
/// - **Direction prior**: the image-space direction pens point from the grip (away from the writer), shared by both
///   stages; up in the frame by default, or derived from the desk calibration (`setDirectionPrior(from:)`).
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
    private var memoFrame: FrameIdentity?
    private var memo: [(key: TraceKey, result: PenTraceDetector.Result?)] = []
    private var neutralOn: Bool?
    private var acceptedTips: [(position: Vec2, anchor: Vec2, time: TimeInterval)] = []
    private var lastCheck: TimeInterval = 0

    /// Image-space direction (normalized coordinates) pens usually point from the grip: away from the writer. Desk
    /// View frames put the writer at the bottom, so up by default; nil = any orientation.
    public var imageDirectionPrior: Vec2? = PenTraceContext.defaultImageDirection

    /// Default image-space direction prior: up in the frame (Desk View puts the writer at the bottom).
    public static let defaultImageDirection = Vec2(0, -1)

    /// An accepted tip is handed to a hand anchored within this many palm sizes of the hand it was traced for.
    public static let acceptedAnchorPalms = 0.5

    /// Creates an empty context.
    public init() {}

    /// Pixel-space unit direction prior for frames of `imageSize` (nil = any orientation).
    public func directionPrior(imageSize: Vec2) -> Vec2? {
        imageDirectionPrior.flatMap { Self.pixelDirection($0, imageSize: imageSize) }
    }

    /// Pixel-space unit vector of the image-space direction `d` for frames of `imageSize` (nil when degenerate).
    public static func pixelDirection(_ d: Vec2, imageSize: Vec2) -> Vec2? {
        let pixel = (d * imageSize).normalized
        return pixel == .zero ? nil : pixel
    }

    /// Derives the direction prior from a desk calibration: desk-space "up" (away from the writer, toward the top of
    /// the calibrated region) mapped back into the image at the desk center. Keeps the default when the mapping is
    /// degenerate there.
    public func setDirectionPrior(from mapping: any DeskMapping) {
        if let d = Self.awayFromWriter(mapping) { imageDirectionPrior = d }
    }

    /// Image-space unit direction of desk-space up at the desk center under `mapping` (nil when degenerate).
    public static func awayFromWriter(_ mapping: any DeskMapping) -> Vec2? {
        let near = mapping.imagePoint(fromDesk: Vec2(0.5, 0.55))
        let far = mapping.imagePoint(fromDesk: Vec2(0.5, 0.45))
        let d = far - near
        guard d.x.isFinite, d.y.isFinite, d.length > 1e-9 else { return nil }
        return d.normalized
    }

    /// Forgets the cache and the skin-exit decision.
    public func reset() {
        cacheTime = nil
        traces.removeAll()
        memoFrame = nil
        memo.removeAll()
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

    /// Records the tip the tip stage accepted (traced, within its motion gate) for the hand whose anchor
    /// (`HandMetrics.anchor`, pixel space) is `anchor` with palm size `palm` px; `tip` is in image space.
    func recordAccepted(_ tip: Vec2, anchor: Vec2, palm: Double, at time: TimeInterval) {
        let gate = Self.acceptedAnchorPalms * palm
        acceptedTips.removeAll { $0.time < time - 1 || $0.anchor.distance(to: anchor) <= gate }
        acceptedTips.append((tip, anchor, time))
        if acceptedTips.count > 4 { acceptedTips.removeFirst(acceptedTips.count - 4) }
    }

    /// The tip stage's accepted tip for the hand whose anchor is `anchor` (pixel space): traced for a hand anchored
    /// within `acceptedAnchorPalms` × `palm` px of it, on a frame before `time` and at most `maxAge` seconds old (the
    /// newest such tip, the closest anchor on ties). Image space.
    func acceptedTip(before time: TimeInterval, anchor: Vec2, palm: Double, maxAge: TimeInterval) -> Vec2? {
        let gate = Self.acceptedAnchorPalms * palm
        var best: (position: Vec2, time: TimeInterval, distance: Double)?
        for a in acceptedTips where a.time < time && time - a.time <= maxAge {
            let d = a.anchor.distance(to: anchor)
            guard d <= gate else { continue }
            if let b = best, b.time > a.time || (b.time == a.time && b.distance <= d) { continue }
            best = (a.position, a.time, d)
        }
        return best?.position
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

    // MARK: - Trace memo

    /// The inputs a `PenTraceDetector` trace of one frame depends on, compared bit for bit (so a memoized result is
    /// exactly what the trace would return).
    struct TraceKey {
        var grip: Vec2
        var guess: Vec2
        var halfWidth: Double
        var palm: Double
        var requireSkinExit: Bool
        var fallbackChecks: Bool

        func matches(_ other: TraceKey) -> Bool {
            grip.x.bitPattern == other.grip.x.bitPattern && grip.y.bitPattern == other.grip.y.bitPattern
                && guess.x.bitPattern == other.guess.x.bitPattern && guess.y.bitPattern == other.guess.y.bitPattern
                && halfWidth.bitPattern == other.halfWidth.bitPattern && palm.bitPattern == other.palm.bitPattern
                && requireSkinExit == other.requireSkinExit && fallbackChecks == other.fallbackChecks
        }
    }

    /// Identifies the frame a memo belongs to: its timestamp, size and pixel storage.
    private struct FrameIdentity: Equatable {
        var time: TimeInterval
        var width: Int
        var height: Int
        var pixels: UnsafeRawPointer?

        init(_ frame: FrameInput) {
            time = frame.timestamp
            width = frame.image.width
            height = frame.image.height
            pixels = frame.image.pixels.withUnsafeBytes { $0.baseAddress }
        }
    }

    /// Most traces memoized per frame (a frame runs a handful).
    static let memoCapacity = 8

    /// The memoized trace of `frame` for `key` (`.some(nil)` when that trace found nothing), or nil when none is kept.
    func memoizedTrace(_ frame: FrameInput, key: TraceKey) -> PenTraceDetector.Result?? {
        guard memoFrame == FrameIdentity(frame) else { return nil }
        guard let hit = memo.first(where: { $0.key.matches(key) }) else { return nil }
        return .some(hit.result)
    }

    /// Memoizes the trace `result` of `frame` for `key`; a new frame drops the earlier frame's traces.
    func memoize(_ result: PenTraceDetector.Result?, _ frame: FrameInput, key: TraceKey) {
        let identity = FrameIdentity(frame)
        if memoFrame != identity {
            memoFrame = identity
            memo.removeAll(keepingCapacity: true)
        }
        if memo.count >= Self.memoCapacity { memo.removeFirst() }
        memo.append((key, result))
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
