import Foundation

/// Finds the pen tip by tracing the pen body in the image outward from the thumb/index pinch.
///
/// All geometry is in pixel space and every length threshold is relative to the hand's palm size, so the detector
/// is resolution-independent. Only a region of interest around the grip (≤ `roiRadius` × palm size) is sampled.
///
/// Steps:
/// 1. Grip point G = thumb-tip/index-tip midpoint; direction guess = wrist → G, pulled toward the prior tip.
/// 2. Coarse fan of rays from G (±60°, ±35° with a prior; 2° steps). Along each ray a perpendicular "bar"
///    response is sampled every 1.5 px at three side offsets (pen width need not be known): the color distance
///    between the pen-side samples and *both* outside samples (min of the two sides, so single edges and a shadow
///    along one side score low). A run of response must start near G; the pen is the ray whose run reaches
///    farthest while still pen-wide (rotated rays leave the pen early; look-alikes such as the desk strip
///    between a light pen and its converging shadow end short of the tip; an ink line continuing from the tip
///    adds no wide reach). Ties go to the stronger run.
///    Grip snapping: unless the grip's own run is clean (starts at G, long, and its final axis is ≥ 90% supported
///    by the image), the fan is also run from points snapped onto bar crossings of perpendicular profiles at
///    0.12 / 0.22 palm along the guess (±0.25 palm sideways; lines must pass within 0.2 palm of G), each re-centered
///    on the pen halfway along its run and fanned again. Among results whose axis is ≥ 80% supported, one replaces
///    the grip's result only when its pen-wide body extends past that result's tip (and, with a clean grip
///    result, is at least 70% as wide). Confidence scales with line support and snap strength.
/// 3. Fine angular refinement (0.5°), then a robust centerline fit (IRLS) from perpendicular profiles along the
///    run, which also measures the body width. Stations stop where the width collapses (an ink line).
/// 4. Tip along the fitted axis (`PenGeometry.locateTip`): the body end is where the structure stops being wide;
///    the tip is the sub-pixel half-contrast point of the final drop of the bar response just past it, with a
///    floor adapted to the desk texture beyond. A thin structure running on past any plausible nib is an ink line
///    leaving the tip, and the tip is placed just past the body end instead.
///
/// Real Desk View frames (`directionPrior` and `requireSkinExit`, both set by `PenTipDetector` by default): landmark
/// directions are unreliable (the wrist is extrapolated past the frame edge), the fingers hide the pen near the grip,
/// and hand shadows, finger creases and the pen's own shadow streak look like pens. There:
/// - the direction guess is pulled toward `directionPrior` (pens point away from the writer, up in the frame);
/// - a run must start where its ray leaves skin (within `skinExitDistance` palm sizes; skin itself is no pen), may
///   start up to `skinRunStartLimit` palm sizes out (past an occluding fingertip), and must lie on the desk clear of
///   skin on both sides for `minFreeLength`; grip snapping reaches farther out and wider;
/// - only pen-like results compete (`maxSkinPenLength`, two-sided `bodyContrast`, a dark nib, no line running on
///   past the tip); the farthest well-supported (else partly supported) one wins, its tip searched with a long
///   tapered nib in mind and then followed along the axis over the dark nib (`PenGeometry.extendNib`);
/// - snapping fans from at most `maxSkinSnapOrigins` distinct crossings.
/// The caller decides whether the skin-exit rules apply (`PenTraceContext.skinExitApplies`: on a skin-colored desk
/// such as wood skin says nothing).
///
/// Fallback (`requireSkinExit`): many grips show no skin exit at all — the pen lies on top of the fingers, leaves
/// between thumb and index, or the skin is too dark or too pale for the skin rule. When the skin-exit trace finds no
/// pen, the plain trace runs instead, and only pen-like results compete as in skin-exit mode (`maxSkinPenLength`,
/// two-sided `bodyContrast`, no line running on past the tip), plus a pen that lies on the desk clear of skin on both
/// sides for `minFreeLength` (a finger edge or crease has skin beside it). The result reports which trace produced
/// it (`PenTracePath`).
public struct PenTraceDetector {
    /// Pixel-space direction the tip usually points from the grip (nil = any orientation).
    public var directionPrior: Vec2?
    /// Whether a pen run must start where the ray leaves skin (the pen emerges from the fingers).
    public var requireSkinExit: Bool
    /// Plain trace restricted to pen-like results (the skin-exit fallback).
    private var fallbackChecks = false

    /// Creates a detector with the default tuning.
    public init(directionPrior: Vec2? = nil, requireSkinExit: Bool = false) {
        self.directionPrior = directionPrior.map { $0.normalized }
        self.requireSkinExit = requireSkinExit
    }

    /// Traces the pen held by `hand`. `prior` (e.g. a predicted tip for this frame) narrows the search.
    /// Returns nil when no pen body is found; `handIndex` is left nil (the caller knows it).
    public func trace(_ frame: FrameInput, hand: HandObservation, prior: PenTipEstimate?) -> PenTipEstimate? {
        traceDetailed(frame, hand: hand, prior: prior)?.estimate
    }

    // MARK: - Tuning

    /// ROI radius around the grip, in palm sizes.
    static let roiRadius = 1.5
    /// A run must start within this distance of the grip, in palm sizes.
    static let runStartLimit = 0.4
    /// Run start limit (palm sizes) with a skin-exit requirement.
    static let skinRunStartLimit = 0.9
    /// Minimum traced length, in palm sizes.
    static let minLength = 0.15
    /// Half-width of the coarse fan (radians) without a prior.
    static let fanHalfWidth = 60.0 * Double.pi / 180
    /// Half-width of the coarse fan (radians) around a prior.
    static let priorFanHalfWidth = 35.0 * Double.pi / 180
    /// Coarse sample step along rays, px.
    static let rayStep = 1.5
    /// Side offsets (px) of the bar response in the coarse fan (`barResponses` hard-codes them).
    static let sideOffsets: [Double] = [3.5, 5.5, 8.5]
    /// Response below this never counts as pen (8-bit color distance units).
    static let responseFloor: Float = 9
    /// Per-sample cap so a few very strong samples do not dominate a run's score.
    static let responseCap: Float = 40
    /// Allowed gap (samples) inside a run.
    static let maxGapSamples = 3
    /// Grip snapping: profile stations along the direction guess and lateral half-range, in palm sizes.
    static let snapStations: [Double] = [0.12, 0.22]
    static let snapLateral = 0.25
    /// A line from a snapped origin must pass within this distance of the grip, in palm sizes.
    static let snapMaxMiss = 0.2
    /// Snapping with a skin-exit requirement: the visible pen starts past the fingers, often farther from the
    /// (lagging) grip landmarks and off their line, so profiles reach farther out and wider (skin is skipped).
    static let skinSnapStations: [Double] = [0.12, 0.25, 0.4, 0.55]
    static let skinSnapLateral = 0.35
    static let skinSnapMaxMiss = 0.3
    /// Most snapped origins fanned from with skin-exit tracing.
    static let maxSkinSnapOrigins = 6
    /// Snapping is skipped when the grip's own best run starts within this distance (palm sizes) and reaches at
    /// least `snapTriggerReach` palm sizes.
    static let snapTriggerStart = 0.06
    static let snapTriggerReach = 0.3
    /// Line support at which a clean grip run is accepted without trying snapped origins.
    static let cleanSupport = 0.95
    /// With a skin-exit requirement and no result supported by `minSupport`, results with at least this support
    /// compete on reach.
    static let partialSupport = 0.5
    /// Results with at least this line support compete on reach.
    static let minSupport = 0.8
    /// Half-width of the fans from snapped origins (radians).
    static let snapFanHalfWidth = 45.0 * Double.pi / 180
    /// With a skin-exit requirement, a run must start within this distance (palm sizes) past skin.
    static let skinExitDistance = 0.08
    /// With a skin-exit requirement, minimum length (palm sizes) of a run lying on the desk clear of skin.
    static let minFreeLength = 0.1
    /// Skin-exit tracing: longest grip → tip distance (palm sizes) and smallest two-sided body contrast (8-bit luma,
    /// over `contrastLength` palm sizes behind the tip) of a result.
    static let maxSkinPenLength = 1.4
    static let minSkinBodyContrast: Float = 10
    static let contrastLength = 0.3
    /// A result whose axis still carries a bar on this fraction of `continuationLength` palm sizes beyond its tip is a
    /// printed line, not a pen.
    static let maxLineContinuation = 0.6
    static let continuationLength = 0.15
    /// A continuing bar whose center is at most this fraction of the brighter side's luma is ink, not a printed line.
    static let inkLumaRatio: Float = 0.65
    /// … and at most this wide (px, or this fraction of the pen width when larger); a wider dark bar is still pen.
    static let inkMaxWidth = 4.5
    static let inkWidthFraction = 0.35
    /// A result's nib (darkest point over `nibLength` palm sizes behind the tip) must be at most this fraction of
    /// the desk's luma.
    static let maxNibLumaRatio = 0.5
    static let nibLength = 0.12
    /// `sustainedNibDarkness`: the nib must be dark over at least this fraction of its stations.
    static let sustainedNibQuantile = 0.4
    /// Nib search length past the body end (fraction of the grip distance) for long tapered nibs.
    static let longNibFraction = 0.3
    /// Farthest a dark nib may extend the located tip, in palm sizes.
    static let maxNibExtension = 0.18
    /// Minimum side offset (palm sizes) of the nib's outside samples.
    static let nibSideOffset = 0.0
    /// Tips closer than this (px) to the frame edge get reduced confidence.
    static let edgeMargin = 10.0

    // MARK: - Implementation

    /// Full trace result with internals the composite detector uses.
    struct Result {
        var estimate: PenTipEstimate
        /// Grip → tip distance in px.
        var length: Double
        /// Estimated pen body width in px.
        var width: Double
        /// Fraction of the grip → tip span along the final axis where a pen-wide bar is actually present.
        var support: Double = 1
        /// Pixel-space end of the pen-wide body (the nib, or an ink line, may continue past it).
        var bodyEnd: Vec2 = .zero
        /// Which trace produced the result.
        var path: PenTracePath = .plain
        /// Fallback results: how dark the nib is along its length relative to the desk beside it
        /// (`sustainedNibDarkness`; low for a dark nib, high when only a stray dark spot — a letter — touches it).
        var nibDarkness: Double?
    }

    /// With `requireSkinExit`: `fallbackOnly` runs only the fallback trace (plain, restricted to pen-like results);
    /// `allowFallback` false runs only the skin-exit trace. With a `memo`, a trace of this frame from the same grip,
    /// direction, fan and palm size (bit for bit) is looked up there instead of run again (see `PenTraceContext`).
    func traceDetailed(
        _ frame: FrameInput, hand: HandObservation, prior: PenTipEstimate?, fallbackOnly: Bool = false,
        allowFallback: Bool = true, memo: PenTraceContext? = nil
    ) -> Result? {
        let size = frame.image.size
        guard let palm = PenGeometry.handScale(hand, imageSize: size),
            let grip = PenGeometry.gripPoint(hand, imageSize: size)
        else { return nil }
        var guess = PenGeometry.directionGuess(hand, grip: grip, imageSize: size)
        if let p = directionPrior {
            // Landmark directions are unreliable on real hands (wrist extrapolated past the frame edge): the
            // prior weighs twice as much as the hand.
            guess = guess.map { ($0 + p * 2).length > 1e-6 ? ($0 + p * 2).normalized : p } ?? p
        }
        var halfWidth = Self.fanHalfWidth
        if let prior {
            let toPrior = frame.toPixels(prior.position) - grip
            if toPrior.length > Self.minLength * palm && toPrior.length < Self.roiRadius * palm {
                guess = guess.map { ($0 + toPrior.normalized * 2).normalized } ?? toPrior.normalized
                halfWidth = Self.priorFanHalfWidth
            }
        }
        guard let guess else { return nil }
        return frame.image.pixels.withUnsafeBufferPointer { buffer -> Result? in
            guard let base = buffer.baseAddress else { return nil }
            let sampler = RGBSampler(base: base, width: frame.image.width, height: frame.image.height)
            // The trace is a pure function of the frame and these inputs: identical ones reuse the memoized result.
            func run(_ tracer: PenTraceDetector) -> Result? {
                let key = PenTraceContext.TraceKey(
                    grip: grip, guess: guess, halfWidth: halfWidth, palm: palm,
                    requireSkinExit: tracer.requireSkinExit, fallbackChecks: tracer.fallbackChecks)
                if let memo, let hit = memo.memoizedTrace(frame, key: key) { return hit }
                let r = tracer.trace(sampler, frame: frame, grip: grip, guess: guess, halfWidth: halfWidth, palm: palm)
                memo?.memoize(r, frame, key: key)
                return r
            }
            guard requireSkinExit else { return run(self) }
            if !fallbackOnly, var r = run(self) {
                r.path = .skinExit
                return r
            }
            // No pen leaves the fingers visibly: the plain trace, restricted to pen-like results.
            guard allowFallback || fallbackOnly else { return nil }
            var plain = self
            plain.requireSkinExit = false
            plain.fallbackChecks = true
            guard var r = run(plain) else { return nil }
            r.path = .fallback
            if let axis = r.estimate.axis {
                let tip = frame.toPixels(r.estimate.position)
                r.nibDarkness = Self.sustainedNibDarkness(sampler, tip: tip, axis: axis, width: r.width, palm: palm)
            }
            return r
        }
    }

    private struct Run {
        var start = 0.0
        var end = 0.0
        var score = 0.0
        var meanResponse = 0.0
        var offset = 0.0
        /// Distance from the grip to where the run stops being pen-wide.
        var reach = 0.0
        /// Score over the pen-wide samples only (an ink line adds nothing).
        var wideScore = 0.0

        /// The pen is the structure reaching farthest from the grip: rays rotated off the pen leave it early,
        /// while strong look-alikes (the desk strip between a light pen and its converging shadow) end short of
        /// the tip. Reach ties (within 2 px) go to the stronger, longer-scoring run.
        func isBetter(than other: Run) -> Bool {
            // A run with a pen-wide part beats a thin-only one (an ink line of the surrounding handwriting).
            if (wideScore > 0) != (other.wideScore > 0) { return wideScore > 0 }
            if abs(reach - other.reach) > 2 { return reach > other.reach }
            if wideScore > 0 && other.wideScore > 0 { return wideScore > other.wideScore }
            return score > other.score
        }
    }

    /// A ray origin to fan from: the grip itself, or a point snapped onto a bar crossing next to it.
    private struct Origin {
        var point: Vec2
        /// Bar response of the snapped crossing (nil for the grip itself).
        var strength: Float?
    }

    private func trace(
        _ sampler: RGBSampler, frame: FrameInput, grip: Vec2, guess: Vec2, halfWidth: Double, palm: Double
    ) -> Result? {
        let maxS = Self.roiRadius * palm
        var buffer = [Float](repeating: 0, count: Int(maxS / Self.rayStep) + 2)
        var offsets = [Int](repeating: 0, count: buffer.count)
        // Skin-exit tracing: a pen ends within `maxSkinPenLength` of the grip, stands out from the desk on *both*
        // sides (a shadow edge or a hand edge has the desk on one side only), has a dark nib and ends there.
        // (No width floor: on clear barrels the fit often catches only the ink refill, 3–5 px.)
        func plausible(_ r: Result) -> Bool {
            let tip = frame.toPixels(r.estimate.position)
            guard tip.distance(to: grip) <= Self.maxSkinPenLength * palm,
                let axis = r.estimate.axis
            else { return false }
            let contrast = PenGeometry.bodyContrast(
                frame.image, tip: tip, axis: axis, width: r.width, length: Self.contrastLength * palm)
            guard contrast >= Self.minSkinBodyContrast else { return false }
            if fallbackChecks {
                // Without a skin exit, the visible pen must still lie on the desk with no skin on either side (a
                // finger edge or crease has skin beside it).
                guard
                    Self.clearOfSkin(sampler, grip: grip, tip: tip, axis: axis, width: r.width) >= Self.minFreeLength
                        * palm
                else { return false }
            } else {
                // A pen has a dark nib; a shadow (of a finger, of the pen) only dims the desk.
                guard
                    Self.nibDarkness(sampler, tip: tip, axis: axis, width: r.width, palm: palm) <= Self.maxNibLumaRatio
                else { return false }
            }
            // A pen ends at its nib; a printed line (the margin, a ruled line) runs on along the same axis.
            let beyond = Self.continuation(sampler, tip: tip, direction: -axis, width: r.width, palm: palm)
            return beyond < Self.maxLineContinuation
        }
        // Fan from the grip. When the pen does not visibly leave the grip itself (the thumb/index midpoint is off
        // the pen axis: tripod grip, landmark error, a missing fingertip), also fan from points snapped onto bar
        // crossings beside it. Candidates are tried best-first until one yields a tip.
        var candidates: [Candidate] = []
        if let fromGrip = fan(
            sampler, origin: Origin(point: grip, strength: nil), grip: grip, guess: guess, halfWidth: halfWidth,
            palm: palm, buffer: &buffer, offsets: &offsets)
        {
            candidates.append(fromGrip)
        }
        // A clean run leaving the grip is trusted when its final axis is well supported by the image; otherwise
        // (an oblique crossing from a grip point beside the pen) the snapped / re-centered candidates compete and
        // the best-supported result wins.
        let gripRunIsClean =
            candidates.first.map {
                $0.run.start <= Self.snapTriggerStart * palm && $0.reach >= Self.snapTriggerReach * palm
            } ?? false
        var results: [Result] = []
        var gripWidth: Double?
        if gripRunIsClean, let first = candidates.first,
            let fromGrip = finish(
                sampler, frame: frame, candidate: first, grip: grip, palm: palm, maxS: maxS, recenterRun: false,
                buffer: &buffer, offsets: &offsets)
        {
            let checked = requireSkinExit || fallbackChecks
            if fromGrip.support >= Self.cleanSupport && (!checked || plausible(fromGrip)) { return fromGrip }
            results.append(fromGrip)
            gripWidth = fromGrip.width
        }
        for origin in snapCandidates(sampler, grip: grip, guess: guess, palm: palm) {
            if let c = fan(
                sampler, origin: origin, grip: grip, guess: guess, halfWidth: halfWidth, palm: palm,
                buffer: &buffer, offsets: &offsets)
            {
                candidates.append(c)
            }
        }
        candidates.sort { $0.isBetter(than: $1) }
        for candidate in candidates.prefix(4) {
            if let result = finish(
                sampler, frame: frame, candidate: candidate, grip: grip, palm: palm, maxS: maxS, recenterRun: true,
                buffer: &buffer, offsets: &offsets)
            {
                results.append(result)
            }
        }
        // Start from the grip's own result (else the best-supported one). Another well-supported result replaces
        // it when its pen-wide body extends past the current tip: the current one stopped short (an oblique axis
        // from a grip point beside the pen). An ink line continuing from the tip is thin and cannot do that.
        func reach(_ p: Vec2) -> Double { (p - grip).dot(guess) }
        var best = results.first { $0.support >= Self.minSupport } ?? results.max { $0.support < $1.support }
        // With a clean grip result, its width also rules out other structures (an older ink line near the grip).
        // Replacements must be clearly pen-wide (an ink stroke is not).
        let minWidth = max(0.7 * (gripWidth ?? 0), 0.04 * palm, 4.5)
        if requireSkinExit {
            // Real pens: the visible part ends at the nib, the farthest well-supported end from the hand.
            // Among well-supported results, else among partly supported ones (a blurred or shadowed barrel); only
            // pen-like ones compete (long printed lines and shadow edges would otherwise outreach the pen).
            let candidates = results.filter(plausible)
            for floor in [Self.minSupport, Self.partialSupport] {
                let supported = candidates.filter { $0.support >= floor }
                if let far = supported.max(by: {
                    reach(frame.toPixels($0.estimate.position)) < reach(frame.toPixels($1.estimate.position))
                }) {
                    return far
                }
            }
            return nil
        }
        if fallbackChecks {
            results = results.filter(plausible)
            best = results.first { $0.support >= Self.minSupport } ?? results.max { $0.support < $1.support }
        }
        for r in results where r.support >= Self.minSupport && r.width >= minWidth {
            guard let current = best else { break }
            if reach(r.bodyEnd) > reach(frame.toPixels(current.estimate.position)) + 3 { best = r }
        }
        return best
    }

    /// The best coarse ray from one origin.
    private struct Candidate {
        var origin: Origin
        var angle: Double
        var run: Run
        /// Projection of the run's wide reach onto the direction guess, measured from the grip.
        var reach: Double

        func isBetter(than other: Candidate) -> Bool {
            if (run.wideScore > 0) != (other.run.wideScore > 0) { return run.wideScore > 0 }
            if abs(reach - other.reach) > 2 { return reach > other.reach }
            return run.score > other.run.score
        }
    }

    private func fan(
        _ sampler: RGBSampler, origin: Origin, grip: Vec2, guess: Vec2, halfWidth: Double, palm: Double,
        buffer: inout [Float], offsets: inout [Int]
    ) -> Candidate? {
        let maxS = Self.roiRadius * palm
        let guessAngle = atan2(guess.y, guess.x)
        let coarseStep = 2.0 * Double.pi / 180
        let snapped = origin.strength != nil
        let maxMiss = (requireSkinExit ? Self.skinSnapMaxMiss : Self.snapMaxMiss) * palm
        let width = snapped ? min(halfWidth, Self.snapFanHalfWidth) : halfWidth
        let count = Int((width / coarseStep).rounded())
        var best: Candidate?
        for k in -count...count {
            let delta = Double(k) * coarseStep
            let angle = guessAngle + delta
            let dir = Vec2(cos(angle), sin(angle))
            // A line from a snapped origin must still pass near the grip.
            if snapped && abs((grip - origin.point).cross(dir)) > maxMiss { continue }
            guard
                var run = scanRay(
                    sampler, grip: origin.point, angle: angle, maxS: maxS, palm: palm, buffer: &buffer,
                    offsets: &offsets, requireSkin: requireSkinExit)
            else { continue }
            let t = delta / halfWidth
            run.score *= 1 - 0.15 * t * t
            let candidate = Candidate(
                origin: origin, angle: angle, run: run, reach: (origin.point + dir * run.reach - grip).dot(guess))
            guard best.map({ candidate.isBetter(than: $0) }) ?? true else { continue }
            // The visible pen lies on the desk beside the fingers: skin on neither side over a minimum length
            // (checked only for a ray that would become the fan's best).
            if requireSkinExit
                && freeLength(sampler, origin: origin.point, direction: dir, run: run) < Self.minFreeLength * palm
            {
                continue
            }
            best = candidate
        }
        return best
    }

    /// Darkest luma near the axis over the last `nibLength` palm sizes behind `tip` (along `axis`, tip → grip),
    /// relative to the brighter desk side next to it: about 0.2–0.45 for a pen's nib, 0.55+ for a cast shadow.
    static func nibDarkness(_ sampler: RGBSampler, tip: Vec2, axis: Vec2, width: Double, palm: Double) -> Double {
        let normal = axis.perpendicular
        let side = min(max(width, 4), 16) / 2 + 6
        var best = Double.infinity
        var s = 0.0
        while s <= nibLength * palm {
            let c = tip + axis * s
            s += 1.5
            guard sampler.contains(c, margin: side + 2) else { continue }
            let desk = Double(
                max(
                    PenGeometry.luma(sampler.sample(c + normal * side)),
                    PenGeometry.luma(sampler.sample(c - normal * side))))
            guard desk > 20 else { continue }
            for lat in [-2.0, -1.0, 0, 1.0, 2.0] {
                best = min(best, Double(PenGeometry.luma(sampler.sample(c + normal * lat))) / desk)
            }
        }
        return best
    }

    /// Like `nibDarkness`, but sustained: per station along the last `nibLength` palm sizes behind `tip`, the darkest
    /// point near the axis relative to the brighter desk side; the result is the `sustainedNibQuantile` quantile over
    /// the stations, so the nib must be dark along a good part of its length (a letter touching the end of a finger's
    /// edge is dark at one spot only).
    static func sustainedNibDarkness(
        _ sampler: RGBSampler, tip: Vec2, axis: Vec2, width: Double, palm: Double
    ) -> Double {
        let normal = axis.perpendicular
        let side = min(max(width, 4), 16) / 2 + 6
        var values: [Double] = []
        var s = 0.0
        while s <= nibLength * palm {
            let c = tip + axis * s
            s += 1.5
            guard sampler.contains(c, margin: side + 2) else { continue }
            let desk = Double(
                max(
                    PenGeometry.luma(sampler.sample(c + normal * side)),
                    PenGeometry.luma(sampler.sample(c - normal * side))))
            guard desk > 20 else { continue }
            var best = Double.infinity
            for lat in [-2.0, -1.0, 0, 1.0, 2.0] {
                best = min(best, Double(PenGeometry.luma(sampler.sample(c + normal * lat))) / desk)
            }
            values.append(best)
        }
        guard !values.isEmpty else { return .infinity }
        values.sort()
        return values[min(values.count - 1, Int(sustainedNibQuantile * Double(values.count)))]
    }

    /// Fraction of stations 6 px … `continuationLength` palm sizes beyond `tip` (along `direction`, tip-ward) where a
    /// faint bar still crosses the axis (±1.5 px): high for a printed line (ruled line, margin) that runs on past the
    /// supposed tip. Dark, thin bars (center at most `inkLumaRatio` of the brighter side, at most `inkMaxWidth` /
    /// `inkWidthFraction` × pen width wide) are ink — fresh ink a down-stroke left along the pen axis ahead of the nib
    /// — and do not count; a wider dark bar is the rest of a nib the trace fell short of, and does.
    static func continuation(
        _ sampler: RGBSampler, tip: Vec2, direction: Vec2, width: Double, palm: Double
    ) -> Double {
        let normal = direction.perpendicular
        let offset = min(max(width / 2 + 2.5, 3.5), 11)
        var hits = 0
        var total = 0
        var s = 6.0
        while s <= max(continuationLength * palm, 12) {
            let p = tip + direction * s
            s += 2
            guard sampler.contains(p, margin: offset + 3) else { continue }
            total += 1
            var bar = false
            var darkest = Float.infinity
            var darkestAt = p
            var darkestSide: Float = 0
            for lat in [-1.5, 0, 1.5] {
                let q = p + normal * lat
                let center = sampler.sample(q)
                if barResponse(sampler, center: center, at: q, normal: normal, offset: offset) >= responseFloor {
                    bar = true
                }
                let side = max(
                    PenGeometry.luma(sampler.sample(q + normal * offset)),
                    PenGeometry.luma(sampler.sample(q - normal * offset)))
                if side > 1, PenGeometry.luma(center) / side < darkest {
                    darkest = PenGeometry.luma(center) / side
                    darkestAt = q
                    darkestSide = side
                }
            }
            guard bar else { continue }
            if darkest <= inkLumaRatio {
                // Dark and thin (narrower than a nib): ink.
                let half = 0.5 * (darkest * darkestSide + darkestSide)
                var dark = 0
                for k in -8...8 where PenGeometry.luma(sampler.sample(darkestAt + normal * Double(k))) <= half {
                    dark += 1
                }
                if Double(dark) <= max(inkMaxWidth, inkWidthFraction * width) { continue }
            }
            hits += 1
        }
        return total == 0 ? 0 : Double(hits) / Double(total)
    }

    /// Length (px) of the grip → `tip` span (along `axis`, tip → grip) where neither side just outside the pen is skin.
    static func clearOfSkin(_ sampler: RGBSampler, grip: Vec2, tip: Vec2, axis: Vec2, width: Double) -> Double {
        let normal = axis.perpendicular
        let side = min(max(width, 4), 16) / 2 + 3
        let length = (grip - tip).dot(axis)
        var free = 0
        var s = 0.0
        while s <= length {
            let p = tip + axis * s
            s += rayStep
            guard sampler.contains(p, margin: side + 1) else { continue }
            if !PenGeometry.isSkin(sampler.sample(p + normal * side))
                && !PenGeometry.isSkin(sampler.sample(p - normal * side))
            {
                free += 1
            }
        }
        return Double(free) * rayStep
    }

    /// Length (px) of `run` whose center and both sides (just outside the bar) are not skin.
    private func freeLength(_ sampler: RGBSampler, origin: Vec2, direction: Vec2, run: Run) -> Double {
        let normal = direction.perpendicular
        let o = run.offset + 3
        var free = 0
        var s = run.start
        while s <= run.end {
            let p = origin + direction * s
            s += Self.rayStep
            guard sampler.contains(p, margin: o + 1), !PenGeometry.isSkin(sampler.sample(p)) else { continue }
            if !PenGeometry.isSkin(sampler.sample(p + normal * o))
                && !PenGeometry.isSkin(sampler.sample(p - normal * o))
            {
                free += 1
            }
        }
        return Double(free) * Self.rayStep
    }

    /// Fine angle, centerline fit and tip location for one coarse candidate.
    private func finish(
        _ sampler: RGBSampler, frame: FrameInput, candidate: Candidate, grip: Vec2, palm: Double, maxS: Double,
        recenterRun: Bool, buffer: inout [Float], offsets: inout [Int]
    ) -> Result? {
        var best = candidate
        let origin = candidate.origin.point
        let fineStep = 0.5 * Double.pi / 180
        for k in -4...4 where k != 0 {
            let angle = candidate.angle + Double(k) * fineStep
            guard
                let run = scanRay(
                    sampler, grip: origin, angle: angle, maxS: maxS, palm: palm, buffer: &buffer, offsets: &offsets)
            else { continue }
            if run.isBetter(than: best.run) {
                best.angle = angle
                best.run = run
            }
        }
        guard best.run.end - best.run.start >= Self.minLength * palm else { return nil }
        var dir = Vec2(cos(best.angle), sin(best.angle))
        var lineOrigin = origin
        let fitFrom = max(best.run.start, 0.1 * palm)
        var fitTo = best.run.end - 4
        var approximateEnd = best.run.end
        // Re-center on the pen halfway along the run and fan again from there: a ray from an origin beside the
        // pen axis crosses the pen obliquely, while rays from a point on the pen only reach the tip when aligned.
        if recenterRun,
            let recentered = recenter(
                sampler, origin: origin, angle: best.angle, run: best.run, palm: palm,
                maxS: maxS, buffer: &buffer, offsets: &offsets)
        {
            dir = Vec2(cos(recentered.angle), sin(recentered.angle))
            // Keep distances measured from (the projection of) the original origin.
            let along = (recentered.origin - origin).dot(dir)
            lineOrigin = recentered.origin - dir * along
            approximateEnd = along + recentered.run.end
            fitTo = approximateEnd - 4
        }
        var line = PenLine(origin: lineOrigin, direction: dir)
        var width = best.run.offset * 2 - 3
        let maxHalfWidth = max(best.run.offset + 2, 8)
        if let fit = PenGeometry.fitCenterline(
            sampler, line: line, from: fitFrom, to: fitTo, maxHalfWidth: maxHalfWidth)
        {
            line = fit.line
            width = fit.width
        }
        guard
            let end = PenGeometry.locateTip(
                sampler, line: line, interiorFrom: fitFrom, approximateEnd: approximateEnd, width: width,
                maxNibFraction: requireSkinExit ? Self.longNibFraction : 0.12, longNib: requireSkinExit)
        else { return nil }
        var tip = end.point
        if requireSkinExit {
            tip = PenGeometry.extendNib(
                sampler, line: line, tip: tip, width: width, maxExtension: Self.maxNibExtension * palm,
                minSide: Self.nibSideOffset * palm)
        }
        let length = tip.distance(to: grip)
        let size = frame.image.size
        guard length >= Self.minLength * palm, tip.x >= 0, tip.y >= 0, tip.x <= size.x, tip.y <= size.y
        else { return nil }
        let lengthFactor = min(1, (best.run.end - best.run.start) / (0.35 * palm))
        let contrastFactor = min(1, best.run.meanResponse / 30)
        var confidence = 0.35 + 0.65 * lengthFactor * contrastFactor
        // A weak snapped crossing is less trustworthy than a pen leaving the grip itself.
        if let strength = best.origin.strength { confidence *= 0.6 + 0.4 * min(1, Double(strength) / 30) }
        // An axis the image only partly supports (oblique to the pen) is less trustworthy.
        let support = Self.lineSupport(sampler, line: line, grip: grip, tip: tip, width: width, palm: palm)
        confidence *= 0.4 + 0.6 * support
        // Tips at the frame edge may be cut off.
        let edgeDistance = min(tip.x, tip.y, size.x - tip.x, size.y - tip.y)
        if edgeDistance < Self.edgeMargin { confidence *= 0.5 + 0.5 * max(0, edgeDistance) / Self.edgeMargin }
        let estimate = PenTipEstimate(
            position: frame.toNormalized(tip), confidence: min(max(confidence, 0), 1), source: .imageTrace,
            axis: -line.direction)
        return Result(estimate: estimate, length: length, width: width, support: support, bodyEnd: end.bodyEnd)
    }

    /// Fraction of stations from 0.1 palm past the grip to 3 px before the tip where a bar of the pen's width
    /// sits on `line` (±0.75 px): an axis through an off-pen grip point crosses the pen obliquely and scores low.
    static func lineSupport(
        _ sampler: RGBSampler, line: PenLine, grip: Vec2, tip: Vec2, width: Double, palm: Double
    ) -> Double {
        let start = (grip - line.origin).dot(line.direction) + 0.1 * palm
        let end = (tip - line.origin).dot(line.direction) - 3
        guard end > start + 3 else { return 0 }
        let offset = min(max(width / 2 + 2.5, 3.5), 11)
        let normal = line.normal
        var hits = 0
        var total = 0
        var s = start
        while s <= end {
            total += 1
            for lat in [-0.75, 0, 0.75] {
                let p = line.point(s, lateral: lat)
                guard sampler.contains(p, margin: offset + 2) else { continue }
                if barResponse(sampler, center: sampler.sample(p), at: p, normal: normal, offset: offset)
                    >= responseFloor
                {
                    hits += 1
                    break
                }
            }
            s += 1.5
        }
        return Double(hits) / Double(max(total, 1))
    }

    /// The pen's center across the coarse ray halfway along its run, and the best ray from there (±20°).
    private func recenter(
        _ sampler: RGBSampler, origin: Vec2, angle: Double, run: Run, palm: Double, maxS: Double,
        buffer: inout [Float], offsets: inout [Int]
    ) -> (origin: Vec2, angle: Double, run: Run)? {
        let dir = Vec2(cos(angle), sin(angle))
        let normal = dir.perpendicular
        let mid = origin + dir * (0.5 * (run.start + run.reach))
        var bestT = 0
        var bestV: Float = -1
        for t in -10...10 {
            let p = mid + normal * Double(t)
            guard sampler.contains(p, margin: 12) else { continue }
            let c = sampler.sample(p)
            let v = barResponse(sampler, center: c, at: p, normal: normal, offset: run.offset)
            // Prefer the current line on ties (a wide pen's response plateau).
            let score = v * (1 - 0.01 * Float(abs(t)))
            if score > bestV {
                bestV = score
                bestT = t
            }
        }
        guard bestV >= Self.responseFloor else { return nil }
        let center = mid + normal * Double(bestT)
        var best: (angle: Double, run: Run)?
        for k in -20...20 {
            let a = angle + Double(k) * Double.pi / 180
            guard
                let r = scanRay(
                    sampler, grip: center, angle: a, maxS: maxS, palm: palm, buffer: &buffer, offsets: &offsets)
            else { continue }
            if best.map({ r.isBetter(than: $0.run) }) ?? true { best = (a, r) }
        }
        guard var found = best, found.run.start <= Self.rayStep, found.run.end >= 4 else { return nil }
        for k in [-0.5, 0.5] {
            let a = found.angle + k * Double.pi / 180
            if let r = scanRay(
                sampler, grip: center, angle: a, maxS: maxS, palm: palm, buffer: &buffer, offsets: &offsets),
                r.isBetter(than: found.run)
            {
                found = (a, r)
            }
        }
        return (center, found.angle, found.run)
    }

    /// Points where a bar (pen-like structure) crosses perpendicular profiles a short way out from the grip along
    /// the direction guess, strongest first: the grip snapped onto the pen.
    private func snapCandidates(_ sampler: RGBSampler, grip: Vec2, guess: Vec2, palm: Double) -> [Origin] {
        let normal = guess.perpendicular
        let reach = (requireSkinExit ? Self.skinSnapLateral : Self.snapLateral) * palm
        let count = Int(reach.rounded())
        var candidates: [Origin] = []
        var profile = [Float](repeating: 0, count: 2 * count + 1)
        for station in requireSkinExit ? Self.skinSnapStations : Self.snapStations {
            let center = grip + guess * (station * palm)
            for j in 0..<profile.count {
                let p = center + normal * Double(j - count)
                guard sampler.contains(p, margin: 12), !requireSkinExit || !PenGeometry.isSkin(sampler.sample(p))
                else {
                    profile[j] = 0
                    continue
                }
                let (r0, r1, r2) = barResponses(sampler, center: sampler.sampleBGRA(p), at: p, normal: normal)
                profile[j] = max(max(max(0, r0), r1), r2)
            }
            // Local maxima (non-maximum suppression over ±5 px), two strongest per station.
            var peaks: [(Int, Float)] = []
            for j in profile.indices where profile[j] >= Self.responseFloor {
                let lo = max(0, j - 5)
                let hi = min(profile.count - 1, j + 5)
                var isPeak = true
                for k in lo...hi where profile[k] > profile[j] || (profile[k] == profile[j] && k < j) {
                    isPeak = false
                    break
                }
                if isPeak { peaks.append((j, profile[j])) }
            }
            peaks.sort { $0.1 > $1.1 }
            for (j, v) in peaks.prefix(2) {
                candidates.append(Origin(point: center + normal * Double(j - count), strength: v))
            }
        }
        guard requireSkinExit else { return candidates }
        // Skin-exit tracing profiles more stations: keep the strongest few distinct crossings (each one costs a fan).
        var kept: [Origin] = []
        for c in candidates.sorted(by: { ($0.strength ?? 0) > ($1.strength ?? 0) })
        where kept.count < Self.maxSkinSnapOrigins && kept.allSatisfy({ $0.point.distance(to: c.point) > 6 }) {
            kept.append(c)
        }
        return kept
    }

    /// Samples the bar response along one ray and returns its best run, or nil when it has none.
    private func scanRay(
        _ sampler: RGBSampler, grip: Vec2, angle: Double, maxS: Double, palm: Double, buffer: inout [Float],
        offsets: inout [Int], requireSkin: Bool = false
    ) -> Run? {
        let dir = Vec2(cos(angle), sin(angle))
        let normal = dir.perpendicular
        // Real fingers may hide the pen between the grip landmarks and its visible end: with a skin-exit
        // requirement a run may start farther out (it must still leave skin).
        let startLimit = Int((requireSkin ? Self.skinRunStartLimit : Self.runStartLimit) * palm / Self.rayStep)
        // Skin exit: the pen leaves the hand, so (with `requireSkin`) a run must start on or just past skin — on
        // the ray, or behind its origin.
        let skinReach = Int((Self.skinExitDistance * palm / Self.rayStep).rounded(.up))
        var behindOrigin = false
        if requireSkin {
            var t = Self.rayStep
            while t <= Self.skinExitDistance * palm && !behindOrigin {
                let p = grip - dir * t
                if sampler.contains(p, margin: 1) && PenGeometry.isSkin(sampler.sample(p)) { behindOrigin = true }
                t += Self.rayStep
            }
        }
        var n = 0
        var s = 0.0
        var lastAbove = -1
        var lastSkin = behindOrigin ? 0 : -1
        // A ray that has met no skin yet may still cross a finger, but only within the usual start limit.
        let skinlessLimit = Int(Self.runStartLimit * palm / Self.rayStep)
        // With a skin-exit requirement, a sample before the ray's first skin (with none behind the origin) can neither
        // start a run (no skin behind it) nor lie inside one (every earlier start lacks skin too). Up to
        // `maxGapSamples` before both scan limits its response cannot change where the scan stops either (it only
        // keeps the scan going for `maxGapSamples` samples, and nothing stops the scan that early: skin met in
        // between stops it `skinReach` ≥ `maxGapSamples` samples later at the soonest). Such samples are not measured.
        let unmeasuredLimit =
            requireSkin && !behindOrigin && skinReach >= Self.maxGapSamples
            ? min(skinlessLimit, startLimit) - Self.maxGapSamples : -1
        while s <= maxS && n < buffer.count {
            let idle = lastAbove < 0 || n - lastAbove > Self.maxGapSamples
            // Past the start limit, nothing more can be gained once no run is in progress; with a skin-exit
            // requirement neither once the ray has been clear of skin (and of any run) for longer than a run
            // may start past skin, nor past `skinlessLimit` without having met skin at all.
            if idle && n > startLimit { break }
            if idle && requireSkin && (lastSkin >= 0 ? n - lastSkin > skinReach : n > skinlessLimit) { break }
            let p = grip + dir * s
            guard sampler.contains(p, margin: 2) else { break }
            let c4 = sampler.sampleBGRA(p)
            let c = RGBSampler.rgb(c4)
            // With a skin-exit requirement only the pen beyond the fingers counts: skin itself is no pen.
            if requireSkin && PenGeometry.isSkin(c) {
                buffer[n] = 0
                offsets[n] = 4
                lastSkin = n
                n += 1
                s += Self.rayStep
                continue
            }
            if lastSkin < 0 && n <= unmeasuredLimit {
                buffer[n] = 0
                offsets[n] = 0
                n += 1
                s += Self.rayStep
                continue
            }
            let (r0, r1, r2) = barResponses(sampler, center: c4, at: p, normal: normal)
            let bestResponse = max(r0, r1, r2)
            // The narrowest offset that (nearly) explains the response: thin lines (ink) pick the smallest.
            let bestOffset = r0 >= 0.85 * bestResponse ? 0 : (r1 >= 0.85 * bestResponse ? 1 : 2)
            buffer[n] = bestResponse
            offsets[n] = bestOffset
            if bestResponse >= Self.responseFloor { lastAbove = n }
            n += 1
            s += Self.rayStep
        }
        func skinBehind(_ i: Int) -> Bool {
            for k in max(0, i - skinReach)...i where offsets[k] & 4 != 0 { return true }
            return i - skinReach < 0 && behindOrigin
        }
        var best: Run?
        var i = 0
        while i < n {
            guard buffer[i] >= Self.responseFloor else {
                i += 1
                continue
            }
            if i > startLimit { break }
            if requireSkin && !skinBehind(i) {
                i += 1
                continue
            }
            var j = i
            var last = i
            var lastWide = -1
            var wideBroken = false
            var gap = 0
            var score = 0.0
            var wideScore = 0.0
            var sum = 0.0
            var samples = 0
            var offsetVotes = SIMD3<Int>(0, 0, 0)
            while j < n {
                if buffer[j] >= Self.responseFloor {
                    // Wide reach only grows contiguously: once the run turns thin (or gaps) for > 3 px, later wide
                    // samples (a stroke of handwriting crossing the ray past the tip) no longer count.
                    if gap > 0 && lastWide >= 0 { wideBroken = true }
                    gap = 0
                    last = j
                    if offsets[j] & 3 > 0 && !wideBroken {
                        lastWide = j
                        wideScore += Double(min(buffer[j], Self.responseCap))
                    } else if lastWide >= 0 && j - lastWide > 2 {
                        wideBroken = true
                    }
                    score += Double(min(buffer[j], Self.responseCap))
                    sum += Double(buffer[j])
                    samples += 1
                    offsetVotes[offsets[j] & 3] += 1
                } else {
                    gap += 1
                    if gap > Self.maxGapSamples { break }
                }
                j += 1
            }
            let vote =
                offsetVotes[0] >= max(offsetVotes[1], offsetVotes[2]) ? 0 : (offsetVotes[1] >= offsetVotes[2] ? 1 : 2)
            // Reach of a wide pen ends where it turns thin (an ink line running on from the tip adds no reach).
            let wideCount = offsetVotes[1] + offsetVotes[2]
            // Thin samples (ink) add no reach once the run has a pen-wide part.
            let reachIndex = lastWide >= 0 && wideCount >= 4 ? lastWide : last
            let run = Run(
                start: Double(i) * Self.rayStep, end: Double(last) * Self.rayStep, score: score * Self.rayStep,
                meanResponse: sum / Double(max(samples, 1)), offset: Self.sideOffsets[vote],
                reach: Double(reachIndex) * Self.rayStep, wideScore: wideCount >= 4 ? wideScore * Self.rayStep : 0)
            if best == nil || run.score > best!.score { best = run }
            i = j + 1
        }
        return best
    }
}

// MARK: - Shared geometry and sampling

/// Which trace found a pen.
public enum PenTracePath: String, Sendable, CaseIterable {
    /// Skin-exit trace: the pen visibly leaves the fingers (real frames on a neutral desk).
    case skinExit
    /// Skin-exit tracing applied but found no pen; the plain trace restricted to pen-like results found it.
    case fallback
    /// Plain trace (skin-exit tracing off: a skin-colored desk, or a bare `PenTraceDetector`).
    case plain
}

/// A line in pixel space: `origin + direction * s` (direction is a unit vector pointing toward the tip).
struct PenLine {
    var origin: Vec2
    var direction: Vec2

    var normal: Vec2 { direction.perpendicular }
    func point(_ s: Double, lateral: Double = 0) -> Vec2 { origin + direction * s + normal * lateral }
}

/// Bilinear RGB sampling of a BGRA buffer (pixel centers at integer + 0.5, clamped at the border).
struct RGBSampler {
    let base: UnsafePointer<UInt8>
    let width: Int
    let height: Int

    @inline(__always) func contains(_ p: Vec2, margin: Double) -> Bool {
        p.x >= margin && p.y >= margin && p.x <= Double(width) - margin && p.y <= Double(height) - margin
    }

    @inline(__always) func pixel(_ x: Int, _ y: Int) -> SIMD3<Float> {
        let i = (y * width + x) * 4
        return SIMD3(Float(base[i + 2]), Float(base[i + 1]), Float(base[i]))
    }

    /// The non-negative integer value of an integer-valued `v` in [0, 2⁵²) without a trapping conversion (adding 2⁵²
    /// puts it exactly into the mantissa bits); always in [0, 2⁵²).
    @inline(__always) private static func index(_ v: Double) -> Int {
        Int(truncatingIfNeeded: (v + 0x1p52).bitPattern & 0x000F_FFFF_FFFF_FFFF)
    }

    /// The BGRA pixel at byte offset `i`, as floats (lanes B, G, R and a zero alpha lane, which keeps the
    /// interpolation vectorized).
    @inline(__always) private func pixel4(_ i: Int) -> SIMD4<Float> {
        let bgr = UnsafeRawPointer(base + i).loadUnaligned(as: UInt32.self).littleEndian & 0x00FF_FFFF
        return SIMD4<Float>(unsafeBitCast(bgr, to: SIMD4<UInt8>.self))
    }

    /// Bilinear RGB sample at `p` (see `sampleBGRA`).
    @inline(__always) func sample(_ p: Vec2) -> SIMD3<Float> {
        Self.rgb(sampleBGRA(p))
    }

    /// Smallest distance (px) from the border at which `sampleInteriorBGRA` may stand in for `sampleBGRA`.
    static let interiorMargin = 1.5

    /// Whether every point within `radius` px of `p` is far enough inside the image for `sampleInteriorBGRA`.
    @inline(__always) func isInterior(_ p: Vec2, radius: Double) -> Bool {
        contains(p, margin: radius + Self.interiorMargin)
    }

    /// `sampleBGRA` for a point at least `interiorMargin` px inside the image, where its clamps are no-ops (p − 0.5
    /// lies in [1, size − 2], so the four pixels are (x0, y0)…(x0 + 1, y0 + 1)): bit-identical, with the two pixels of
    /// each row loaded at once.
    @inline(__always) func sampleInteriorBGRA(_ p: Vec2) -> SIMD4<Float> {
        let f = p - 0.5
        let fl = f.rounded(.down)
        let t = f - fl
        let x0 = Self.index(fl.x)
        let y0 = Self.index(fl.y)
        let i = (y0 &* width &+ x0) &* 4
        let top2 = pixelPair(i)
        let bottom2 = pixelPair(i &+ width &* 4)
        let tx = Float(t.x)
        let ty = Float(t.y)
        let a = top2.lowHalf
        let b = top2.highHalf
        let c = bottom2.lowHalf
        let d = bottom2.highHalf
        let top = a + (b - a) * tx
        let bottom = c + (d - c) * tx
        return top + (bottom - top) * ty
    }

    /// The BGRA pixels at byte offsets `i` and `i + 4` as floats (alpha lanes zero), from one load.
    @inline(__always) private func pixelPair(_ i: Int) -> SIMD8<Float> {
        let raw = UnsafeRawPointer(base + i).loadUnaligned(as: UInt64.self).littleEndian & 0x00FF_FFFF_00FF_FFFF
        return SIMD8<Float>(unsafeBitCast(raw, to: SIMD8<UInt8>.self))
    }

    /// The R, G, B lanes of a `sampleBGRA` result.
    @inline(__always) static func rgb(_ v: SIMD4<Float>) -> SIMD3<Float> {
        SIMD3(v[2], v[1], v[0])
    }

    /// Bilinear sample at `p` in BGRA lane order (alpha zero). All four lanes are interpolated at once, each with the
    /// same per-channel arithmetic as a scalar interpolation, so the R, G, B lanes are bit-identical to interpolating
    /// each channel separately.
    ///
    /// The hot path of every pen trace, so it avoids trapping conversions and overflow checks: coordinates are clamped
    /// into the image first and the integer indices are clamped again (memory-safe for any input, NaN included).
    @inline(__always) func sampleBGRA(_ p: Vec2) -> SIMD4<Float> {
        let fx = min(max(p.x - 0.5, 0), Double(width - 1))
        let fy = min(max(p.y - 0.5, 0), Double(height - 1))
        // fx, fy ≥ 0: truncation is the floor, and floor(fx) == Double(Int(fx)) exactly.
        let flx = fx.rounded(.down)
        let fly = fy.rounded(.down)
        let x0 = min(Self.index(flx), width &- 1)
        let y0 = min(Self.index(fly), height &- 1)
        let x1 = min(x0 &+ 1, width &- 1)
        let y1 = min(y0 &+ 1, height &- 1)
        let tx = Float(fx - flx)
        let ty = Float(fy - fly)
        let row0 = y0 &* width
        let row1 = y1 &* width
        let a = pixel4((row0 &+ x0) &* 4)
        let b = pixel4((row0 &+ x1) &* 4)
        let c = pixel4((row1 &+ x0) &* 4)
        let d = pixel4((row1 &+ x1) &* 4)
        let top = a + (b - a) * tx
        let bottom = c + (d - c) * tx
        return top + (bottom - top) * ty
    }
}

/// Bar response at `p` across `normal`: how much the pen-side samples differ from *both* outside samples at
/// ±`offset` (min of the two sides, so a single edge or a shadow on one side scores low). Pen-side samples are
/// the center and, for wide offsets, the points 3 px inside each edge — so pens whose center matches the desk
/// (a white pen with a highlight on white paper) still respond through their shaded edges.
@inline(__always) func barResponse(
    _ sampler: RGBSampler, center c: SIMD3<Float>, at p: Vec2, normal n: Vec2, offset o: Double
) -> Float {
    let l = sampler.sample(p + n * o)
    let r = sampler.sample(p - n * o)
    // min / max commute with the (monotonic, correctly rounded) square root: one root instead of four.
    var v = min(squaredColorDistance(c, l), squaredColorDistance(c, r))
    if o >= 5 {
        let il = sampler.sample(p + n * (o - 3))
        let ir = sampler.sample(p - n * (o - 3))
        v = max(v, min(squaredColorDistance(il, l), squaredColorDistance(ir, r)))
    }
    return v.squareRoot()
}

/// `barResponse` at the three `PenTraceDetector.sideOffsets` (3.5, 5.5 and 8.5 px) in one pass, on BGRA samples
/// (`RGBSampler.sampleBGRA`, center `c` included): the inner samples of the 8.5 px offset (at 8.5 − 3 = 5.5 px) are the
/// outer samples of the 5.5 px one, so they are sampled once. Bit-identical to three `barResponse` calls.
@inline(__always) func barResponses(
    _ sampler: RGBSampler, center c: SIMD4<Float>, at p: Vec2, normal n: Vec2
) -> (Float, Float, Float) {
    // `n` is a unit vector: every sample lies within 8.5 px of `p` (the interior fast path when all of them are inside).
    if sampler.isInterior(p, radius: 8.5) {
        return barResponses(center: c, at: p, normal: n) { sampler.sampleInteriorBGRA($0) }
    }
    return barResponses(center: c, at: p, normal: n) { sampler.sampleBGRA($0) }
}

@inline(__always) private func barResponses(
    center c: SIMD4<Float>, at p: Vec2, normal n: Vec2, sample: (Vec2) -> SIMD4<Float>
) -> (Float, Float, Float) {
    let l0 = sample(p + n * 3.5)
    let r0 = sample(p - n * 3.5)
    let l1 = sample(p + n * 5.5)
    let r1 = sample(p - n * 5.5)
    let il1 = sample(p + n * 2.5)
    let ir1 = sample(p - n * 2.5)
    let l2 = sample(p + n * 8.5)
    let r2 = sample(p - n * 8.5)
    let v0 = min(squaredColorDistance(c, l0), squaredColorDistance(c, r0))
    let outer1 = min(squaredColorDistance(c, l1), squaredColorDistance(c, r1))
    let v1 = max(outer1, min(squaredColorDistance(il1, l1), squaredColorDistance(ir1, r1)))
    let outer2 = min(squaredColorDistance(c, l2), squaredColorDistance(c, r2))
    let v2 = max(outer2, min(squaredColorDistance(l1, l2), squaredColorDistance(r1, r2)))
    return (v0.squareRoot(), v1.squareRoot(), v2.squareRoot())
}

/// `squaredColorDistance` of two BGRA samples: the same sum, in the same R, G, B order, so bit-identical (the alpha
/// lane of `RGBSampler.sampleBGRA` is zero, and adding +0 to a sum of squares changes nothing).
@inline(__always) func squaredColorDistance(_ a: SIMD4<Float>, _ b: SIMD4<Float>) -> Float {
    let d = a - b
    let q = d * d
    return (q[2] + q[1] + q[0] + q[3]) / 3
}

/// Color distance in 8-bit units: RGB Euclidean distance / √3 (a pure luma step of Δ gives Δ).
@inline(__always) func colorDistance(_ a: SIMD3<Float>, _ b: SIMD3<Float>) -> Float {
    squaredColorDistance(a, b).squareRoot()
}

/// Square of `colorDistance`.
@inline(__always) func squaredColorDistance(_ a: SIMD3<Float>, _ b: SIMD3<Float>) -> Float {
    let d = a - b
    return (d * d).sum() / 3
}

enum PenGeometry {
    /// Typical dark ink / nib color, and the color distance from it at which a body is told apart by color.
    static let darkInk = SIMD3<Float>(32, 32, 38)
    static let distinctBodyDistance: Float = 40

    /// Interior luma at or above which a pen body counts as light.
    static let lightBodyLuma: Float = 110

    static func luma(_ c: SIMD3<Float>) -> Float { 0.299 * c.x + 0.587 * c.y + 0.114 * c.z }

    /// Whether `c` looks like `desk` darkened by a cast shadow: same chromaticity (r, g share of r + g + b; stable
    /// across wood grain and shading), brightness factor 0.38–0.97.
    static func isShadow(_ c: SIMD3<Float>, desk d: SIMD3<Float>) -> Bool {
        let cs = c.sum()
        let ds = d.sum()
        guard ds >= 45, cs >= 20 else { return false }
        let k = cs / ds
        guard k >= 0.38, k <= 0.97 else { return false }
        let dr = c.x / cs - d.x / ds
        let dg = c.y / cs - d.y / ds
        let tolerance = 0.02 + 6 / cs
        return dr * dr + dg * dg <= tolerance * tolerance
    }

    /// Follows a dark nib forward from `tip` along `line`: at each 0.5 px station the darkest point near the
    /// tracked centerline is compared with the *brighter* of the two sides just outside the pen (a shadow or an
    /// ink stroke touching one side of the apex does not end it). The apex is the half-darkness crossing past the
    /// last station at least 40% as dark as the nib just behind `tip`, at most `maxExtension` px ahead.
    static func extendNib(
        _ sampler: RGBSampler, line: PenLine, tip: Vec2, width: Double, maxExtension: Double, minSide: Double = 0
    ) -> Vec2 {
        let n = line.normal
        let w = min(max(width, 4), 16)
        // Outside the pen even when the fit only caught its dark core (a clear barrel's ink refill).
        let side = max(w / 2 + 4, minSide)
        let s0 = (tip - line.origin).dot(line.direction)
        var lateral = (tip - line.origin).dot(n)
        func darkness(_ s: Double, _ l: Double) -> Float? {
            let q = line.point(s, lateral: l)
            guard sampler.contains(q, margin: side + 2) else { return nil }
            let out = max(luma(sampler.sample(q + n * side)), luma(sampler.sample(q - n * side)))
            return out - luma(sampler.sample(q))
        }
        // Lock onto the dark core just behind the tip (the fitted line may sit on a body edge).
        let back = s0 - 4
        var best: Float = -.infinity
        var l = lateral - w / 2 - 2
        while l <= lateral + w / 2 + 2 {
            if let d = darkness(back, l), d > best {
                best = d
                lateral = l
            }
            l += 0.5
        }
        guard best > 0 else { return tip }
        // The nib is straight along the axis: the tracked center may drift only slowly and a few px in total
        // (a shadow or an ink stroke leaving the apex at an angle must not pull it along).
        let locked = lateral
        let step = 0.5
        var reference: [Float] = []
        var s = s0 - 6
        var levels: [(s: Double, lateral: Double, dark: Float)] = []
        while s <= s0 + maxExtension {
            var stationBest: Float = -.infinity
            var stationLat = lateral
            for k in -1...1 {
                let candidate = lateral + Double(k) * 0.125
                guard abs(candidate - locked) <= 1.5 else { continue }
                if let d = darkness(s, candidate), d > stationBest {
                    stationBest = d
                    stationLat = candidate
                }
            }
            guard stationBest > -.infinity else { break }
            lateral = stationLat
            if s <= s0 { reference.append(stationBest) }
            levels.append((s, lateral, stationBest))
            s += step
        }
        guard !reference.isEmpty else { return tip }
        let level = reference.sorted()[reference.count / 2]
        let threshold = max(10, 0.4 * level)
        guard level >= threshold else { return tip }
        var last = -1
        var gap = 0
        for (i, v) in levels.enumerated() {
            if v.dark >= threshold {
                last = i
                gap = 0
            } else if last >= 0 {
                gap += 1
                if gap > 3 { break }
            }
        }
        guard last >= 0 else { return tip }
        var apexS = levels[last].s
        let half = max(threshold, level / 2)
        if last + 1 < levels.count, levels[last].dark > half {
            let a = levels[last].dark
            let b = levels[last + 1].dark
            if a > b { apexS += step * Double(min(max((a - half) / (a - b), 0), 1)) }
        }
        guard apexS > s0 else { return tip }
        return line.point(apexS, lateral: levels[last].lateral)
    }

    /// Whether `c` looks like skin: clearly red-dominant (r above g and b by a margin), not too dark, not pink.
    @inline(__always) static func isSkin(_ c: SIMD3<Float>) -> Bool {
        // Skin keeps green at or above blue; red ink and a notebook's red margin line are pinkish (blue ≥ green).
        c.x >= 45 && c.x - c.y >= 24 && c.x - c.z >= 30 && c.y >= c.z - 3
    }

    /// Mean wideness below which a continuation past the body end counts as a thin ink line.
    static let thinContinuation: Float = 0.3

    /// Per-channel median color.
    static func medianColor<C: Collection>(_ colors: C) -> SIMD3<Float> where C.Element == SIMD3<Float> {
        guard !colors.isEmpty else { return .zero }
        let r = colors.map(\.x).sorted()
        let g = colors.map(\.y).sorted()
        let b = colors.map(\.z).sorted()
        let m = colors.count / 2
        return SIMD3(r[m], g[m], b[m])
    }

    /// Palm size (`HandMetrics.palmSize`), else — when the wrist and MCP landmarks are missing (a hand reaching
    /// in from the frame edge) — `spreadToPalm` × the RMS distance of the confident joints from their centroid
    /// (at least six joints).
    static func handScale(_ hand: HandObservation, imageSize: Vec2) -> Double? {
        if let palm = HandMetrics.palmSize(hand, imageSize: imageSize) { return palm }
        let points = HandJoint.allCases.compactMap { HandMetrics.pixel($0, hand, imageSize) }
        guard points.count >= 6 else { return nil }
        let centroid = points.reduce(Vec2.zero, +) / Double(points.count)
        let meanSquare = points.reduce(0) { $0 + ($1 - centroid).dot($1 - centroid) } / Double(points.count)
        let scale = spreadToPalm * meanSquare.squareRoot()
        return scale.isFinite && scale > 1 ? scale : nil
    }

    /// RGB color of the pixel containing `p` (pixel space, clamped to the image).
    static func color(_ image: BGRAImage, at p: Vec2) -> SIMD3<Float> {
        let x = min(max(Int(p.x), 0), image.width - 1)
        let y = min(max(Int(p.y), 0), image.height - 1)
        let i = (y * image.width + x) * 4
        return SIMD3(Float(image.pixels[i + 2]), Float(image.pixels[i + 1]), Float(image.pixels[i]))
    }

    /// Median luma contrast of the pen body over `length` px behind `tip` (along `axis`, tip → grip): per station
    /// the bar contrast min(|center − left|, |center − right|) at `width`/2 + 4 px, best over ±3 px laterally. A
    /// pen stands out from the desk on both sides; a soft shadow or a blurred hand edge does not.
    static func bodyContrast(_ image: BGRAImage, tip: Vec2, axis: Vec2, width: Double, length: Double) -> Float {
        let n = axis.perpendicular
        let side = min(max(width, 4), 16) / 2 + 4
        var values: [Float] = []
        var s = 6.0
        while s <= max(length, 8) {
            let c = tip + axis * s
            var best: Float = 0
            var l = -3.0
            while l <= 3 {
                let q = c + n * l
                let center = luma(color(image, at: q))
                let a = abs(luma(color(image, at: q + n * side)) - center)
                let b = abs(luma(color(image, at: q - n * side)) - center)
                best = max(best, min(a, b))
                l += 1
            }
            values.append(best)
            s += 2
        }
        values.sort()
        return values[values.count / 2]
    }

    /// Palm size per RMS joint spread (median over real Desk View hands, ~1.5).
    static let spreadToPalm = 1.5

    /// Thumb-tip / index-tip midpoint in pixel space (either one alone when the other is missing).
    static func gripPoint(_ hand: HandObservation, imageSize: Vec2) -> Vec2? {
        let thumb = HandMetrics.pixel(.thumbTip, hand, imageSize)
        let index = HandMetrics.pixel(.indexTip, hand, imageSize)
        switch (thumb, index) {
        case (let t?, let i?): return (t + i) / 2
        case (let t?, nil): return t
        case (nil, let i?): return i
        default: return nil
        }
    }

    /// Initial grip → tip direction: wrist → grip, else index MCP → grip.
    static func directionGuess(_ hand: HandObservation, grip: Vec2, imageSize: Vec2) -> Vec2? {
        for joint in [HandJoint.wrist, .indexMCP, .middleMCP] {
            if let p = HandMetrics.pixel(joint, hand, imageSize), p.distance(to: grip) > 1e-6 {
                return (grip - p).normalized
            }
        }
        return nil
    }

    /// Robust centerline fit from perpendicular profiles at stations along `line` between `from` and `to`.
    /// Each profile's pen edges are its half-contrast crossings between the center color and each side's own
    /// background, so a shadow on one side does not shift the center much. Returns the refit line (same
    /// orientation, origin moved onto the centerline) and the median width.
    static func fitCenterline(
        _ sampler: RGBSampler, line: PenLine, from: Double, to: Double, maxHalfWidth: Double, search: Int = 3
    ) -> (line: PenLine, width: Double)? {
        guard to - from > 6 else { return nil }
        let reach = Double(Int(min(maxHalfWidth + 4, 16)))
        let lateralCount = Int(reach) * 2 + 1
        let sideOffset = Int((maxHalfWidth - 2).rounded())
        var profile = [SIMD3<Float>](repeating: .zero, count: lateralCount)
        var measured: [(s: Double, center: Double, width: Double, weight: Double)?] = []
        let stationStep = max(2.0, (to - from) / 32)
        var s = from
        while s <= to {
            for j in 0..<lateralCount {
                profile[j] = sampler.sample(line.point(s, lateral: Double(j) - reach))
            }
            let m = measureProfile(profile, mid: Int(reach), offset: sideOffset, search: search)
            measured.append(m.map { (s, $0.center - reach, $0.width, $0.contrast) })
            s += stationStep
        }
        // Keep the body: stations from the grip side until the width collapses (e.g. onto an ink line that
        // continues from the tip), using the upper-quartile width of the first half as the reference.
        let firstHalf = measured.prefix(max(1, measured.count / 2)).compactMap { $0?.width }.sorted()
        guard !firstHalf.isEmpty else { return nil }
        let reference = firstHalf[min(firstHalf.count - 1, firstHalf.count * 3 / 4)]
        var stations: [(s: Double, center: Double, width: Double, weight: Double)] = []
        var narrow = 0
        for m in measured {
            if let m, m.width >= 0.6 * reference {
                stations.append(m)
                narrow = 0
            } else {
                narrow += 1
                if narrow >= 3 && !stations.isEmpty { break }
            }
        }
        guard stations.count >= 3 else { return nil }
        // Iteratively reweighted least squares of lateral = a + b * s.
        var weights = stations.map { min($0.weight, 20) }
        var a = 0.0
        var b = 0.0
        for _ in 0..<4 {
            var sw = 0.0
            var ss = 0.0
            var sl = 0.0
            var sss = 0.0
            var ssl = 0.0
            for (st, w) in zip(stations, weights) {
                sw += w
                ss += w * st.s
                sl += w * st.center
                sss += w * st.s * st.s
                ssl += w * st.s * st.center
            }
            let det = sw * sss - ss * ss
            guard sw > 0, abs(det) > 1e-9 else { return nil }
            b = (sw * ssl - ss * sl) / det
            a = (sl - b * ss) / sw
            for i in stations.indices {
                let r = abs(stations[i].center - (a + b * stations[i].s))
                weights[i] = min(stations[i].weight, 20) / (1 + (r / 1.0) * (r / 1.0))
            }
        }
        // The fit refines the fan direction; a large turn means it locked onto something else.
        guard abs(b) < 0.2 else { return nil }
        let p0 = line.point(0, lateral: a)
        let p1 = line.point(100, lateral: a + 100 * b)
        let widths = stations.map(\.width).sorted()
        return (PenLine(origin: p0, direction: (p1 - p0).normalized), widths[widths.count / 2])
    }

    /// Center (index units) and width of the bar around `mid` in a perpendicular color profile.
    private static func measureProfile(
        _ profile: [SIMD3<Float>], mid approximateMid: Int, offset o: Int, search: Int
    ) -> (
        center: Double, width: Double, contrast: Double
    )? {
        let n = profile.count
        // The bar center: the lateral position with the strongest bar response (the ray need not be centered).
        guard n > 2 * o + 2 else { return nil }
        var mid = approximateMid
        var bestScore: Float = -1
        let lower = max(o, approximateMid - search)
        let upper = min(n - o - 1, approximateMid + search)
        guard lower <= upper else { return nil }
        for j in lower...upper {
            var v = min(colorDistance(profile[j], profile[j - o]), colorDistance(profile[j], profile[j + o]))
            if o >= 5 {
                v = max(
                    v,
                    min(
                        colorDistance(profile[j - o + 3], profile[j - o]),
                        colorDistance(profile[j + o - 3], profile[j + o])))
            }
            if v > bestScore {
                bestScore = v
                mid = j
            }
        }
        mid = min(max(mid, 1), n - 2)
        let pen = (profile[mid - 1] + profile[mid] + profile[mid + 1]) / 3
        func edge(_ step: Int) -> (position: Double, contrast: Float)? {
            // Side background: the sample farthest (in color) from the pen among the outer half of the side.
            var bgDistance: Float = 0
            var j = mid + step
            while j >= 0 && j < n {
                bgDistance = max(bgDistance, colorDistance(profile[j], pen))
                j += step
            }
            guard bgDistance >= PenTraceDetector.responseFloor else { return nil }
            let half = bgDistance / 2
            var prev = colorDistance(profile[mid], pen)
            j = mid + step
            while j >= 0 && j < n {
                let d = colorDistance(profile[j], pen)
                if d >= half {
                    let t = Double((half - prev) / max(d - prev, 1e-3))
                    return (Double(j - step) + Double(step) * t, bgDistance)
                }
                prev = d
                j += step
            }
            return nil
        }
        guard let left = edge(-1), let right = edge(1) else { return nil }
        let width = right.position - left.position
        guard width > 1.5 else { return nil }
        return ((left.position + right.position) / 2, width, Double(min(left.contrast, right.contrast)))
    }

    /// Locates the tip along `line` (distances along the line, px) for a pen of body `width`, starting in the pen
    /// interior at `interiorFrom`, with the bar ending near `approximateEnd`.
    ///
    /// 1. Body end: the last sustained station where the samples well inside both body edges still differ from the
    ///    outside about as much as the pen does (a *wide* structure). Thin structures past it — the tapering nib,
    ///    but also an ink line leaving the tip — do not count. A side much weaker than the other (the pen's own
    ///    shadow alongside it) is ignored.
    /// 2. The tip is the sub-pixel half-contrast point of the final drop of the bar response just past the body end
    ///    (within `maxNibFraction` × grip distance, at least 6 px). `nibFrom` (just past a color marker band) makes
    ///    the nib's own contrast, not the band's, set the "still pen" level.
    /// 3. When the width test held along the body and the thin structure runs on farther than any plausible nib
    ///    (> max(4.5 px, 0.55 × width)), it is an ink line continuing from the tip (ink and nib apex look alike),
    ///    and the tip is placed just past the body end.
    static func locateTip(
        _ sampler: RGBSampler, line: PenLine, interiorFrom: Double, approximateEnd: Double, width: Double,
        maxNibFraction: Double = 0.12, nibFrom: Double? = nil, longNib: Bool = false
    ) -> (point: Vec2, distance: Double, contrast: Double, bodyEnd: Vec2)? {
        let step = 0.5
        let lo = max(interiorFrom, 0)
        let hi = approximateEnd + 24
        let count = Int((hi - lo) / step) + 1
        guard count > 8 else { return nil }
        let w = max(width, 3)
        let offset = min(max(w / 2 + 2.5, 3.5), 11)
        let inner = 0.6 * w / 2
        let widthInformative = inner >= 1.9
        let reach = Int((w / 2 + 3).rounded(.up))
        let lats: [Double] = [-1.5, -0.75, 0, 0.75, 1.5]
        var response = [Float](repeating: 0, count: count)
        var wideness = [Float](repeating: 0, count: count)
        var bestLat = [Double](repeating: 0, count: count)
        var valid = count
        let n = line.normal
        for i in 0..<count {
            let s = lo + Double(i) * step
            guard sampler.contains(line.point(s), margin: max(offset, Double(reach)) + 3) else {
                valid = i
                break
            }
            var best: Float = 0
            var bestScore: Float = -1
            var lat = 0.0
            for l in lats {
                let q = line.point(s, lateral: l)
                let v = barResponse(sampler, center: sampler.sample(q), at: q, normal: n, offset: offset)
                // Prefer the fitted centerline: wide pens have a flat response plateau across small shifts.
                let score = v * (1 - 0.08 * Float(abs(l)))
                if score > bestScore {
                    bestScore = score
                    best = v
                    lat = l
                }
            }
            response[i] = best
            bestLat[i] = lat
        }
        guard valid > 8 else { return nil }
        // Response floor from the desk texture beyond the bar (low-contrast pens need a low floor).
        let aheadStart = Int((approximateEnd + 6 - lo) / step)
        var floor = PenTraceDetector.responseFloor
        if aheadStart >= 0 && aheadStart + 6 <= valid {
            let ahead = Array(response[aheadStart..<valid]).sorted()
            floor = min(max(2.5 * ahead[ahead.count / 2], 6), PenTraceDetector.responseFloor + 3)
        }
        // Wideness: do the samples well inside the body edges still differ from outside, as much as the pen does?
        let edge = offset - 3
        for i in 0..<valid where response[i] >= floor {
            guard widthInformative else {
                wideness[i] = 1
                continue
            }
            let q = line.point(lo + Double(i) * step, lateral: bestLat[i])
            let c = sampler.sample(q)
            // Per side: (inner-or-edge contrast, pen contrast) against that side's outside sample. A side whose
            // pen contrast is much weaker than the other's (e.g. the pen's own shadow beside it) is ignored.
            func side(_ sign: Double) -> (value: Float, reference: Float) {
                let out = sampler.sample(q + n * (offset * sign))
                let atEdge = edge >= 2 ? colorDistance(sampler.sample(q + n * (edge * sign)), out) : 0
                let atInner = colorDistance(sampler.sample(q + n * (inner * sign)), out)
                return (max(atInner, atEdge), max(colorDistance(c, out), atEdge))
            }
            let left = side(1)
            let right = side(-1)
            let minReference = max(floor, 0.4 * max(left.reference, right.reference))
            var ratio: Float = 2
            if left.reference >= minReference { ratio = min(ratio, left.value / left.reference) }
            if right.reference >= minReference { ratio = min(ratio, right.value / right.reference) }
            wideness[i] = ratio > 1.5 ? 0 : min(ratio, 1)
        }
        // 1. Body end (wideness box-smoothed over ±2 px).
        var wide = [Bool](repeating: false, count: valid)
        var acc: Float = 0
        let half = 4
        for i in 0..<min(valid, half) { acc += wideness[i] }
        for i in 0..<valid {
            if i + half < valid { acc += wideness[i + half] }
            if i - half - 1 >= 0 { acc -= wideness[i - half - 1] }
            let n = min(valid - 1, i + half) - max(0, i - half) + 1
            wide[i] = acc / Float(n) >= 0.5 && response[i] >= floor
        }
        // A body whose color differs from dark ink (light, or clearly colored) is also recognized by its color:
        // the center still matches the interior's body color, which neither the dark nib nor ink lines do. For
        // such pens too thin for the width test, color is the only body evidence.
        let interiorCount = max(1, min(valid, Int((approximateEnd - 10 - lo) / step)))
        var centers = [SIMD3<Float>](repeating: .zero, count: valid)
        for i in 0..<valid { centers[i] = sampler.sample(line.point(lo + Double(i) * step, lateral: bestLat[i])) }
        let bodyColor = Self.medianColor(centers.prefix(interiorCount))
        let deskColor = Self.medianColor(
            (0..<interiorCount).map { sampler.sample(line.point(lo + Double($0) * step, lateral: Double(reach) + 1)) })
        let inkDistance = colorDistance(bodyColor, Self.darkInk)
        let colorBody = inkDistance >= Self.distinctBodyDistance && nibFrom == nil
        if colorBody {
            let tolerance = 0.5 * min(inkDistance, max(colorDistance(bodyColor, deskColor), floor))
            if !widthInformative {
                for i in 0..<valid {
                    wide[i] = response[i] >= floor && colorDistance(centers[i], bodyColor) < tolerance
                }
            }
        }
        let bodyLuma = Self.luma(bodyColor)
        if widthInformative && bodyLuma >= Self.lightBodyLuma && nibFrom == nil {
            for i in 0..<valid where response[i] >= floor && abs(Self.luma(centers[i]) - bodyLuma) < 0.25 * bodyLuma {
                wide[i] = true
            }
        }
        // A cast shadow is the local desk color scaled by a common factor (all channels alike, desk chroma kept);
        // the pen has its own color. When the pen interior does not itself look like that (a dark neutral pen on a
        // neutral desk), shadow-like stations are neither body nor nib: a hovering pen's shadow cast along its
        // axis must not extend it.
        var shadow = [Bool](repeating: false, count: valid)
        var axisColor = [SIMD3<Float>](repeating: .zero, count: valid)
        var deskRef = [SIMD3<Float>](repeating: .zero, count: valid)
        for i in 0..<valid {
            // On the axis itself: beside a narrow nib apex lies the pen's own (touching) shadow.
            let q = line.point(lo + Double(i) * step)
            let a = sampler.sample(q + n * (Double(reach) + 2))
            let b = sampler.sample(q - n * (Double(reach) + 2))
            axisColor[i] = sampler.sample(q)
            deskRef[i] = Self.luma(a) >= Self.luma(b) ? a : b
        }
        // A shadow is also clearly lighter than the nib (the darkest part of the pen near its end); on a dark
        // neutral desk where the two look alike, nothing is called shadow.
        var nibLuma = Float.infinity
        let provisionalEnd = max(0, min(valid - 1, Int((approximateEnd - lo) / step)))
        for i in max(0, provisionalEnd - 60)...min(valid - 1, provisionalEnd + 12) {
            nibLuma = min(nibLuma, Self.luma(axisColor[i]))
        }
        for i in 0..<valid {
            // On a tinted desk (wood) keeping the desk's chromaticity already rules out a neutral or colored nib;
            // on a neutral desk only lightness separates a shadow from a dark nib.
            let d = deskRef[i]
            let tinted = (d.max() - d.min()) >= 0.15 * d.max()
            let lighterThanNib = Self.luma(axisColor[i]) >= nibLuma + max(12, 0.15 * Self.luma(d))
            shadow[i] = (tinted || lighterThanNib) && Self.isShadow(axisColor[i], desk: d)
        }
        // Only sustained (≥ 3 px) shadow-like stretches count: the blurred edge of a dark neutral nib on a neutral
        // desk is briefly shadow-like too.
        var shadowRun = [Bool](repeating: false, count: valid)
        var runStart = -1
        for i in 0...valid {
            if i < valid && shadow[i] {
                if runStart < 0 { runStart = i }
            } else if runStart >= 0 {
                if i - runStart >= 6 { for k in runStart..<i { shadowRun[k] = true } }
                runStart = -1
            }
        }
        let shadowInterior = (0..<interiorCount).filter { shadow[$0] }.count
        let shadowTestValid = shadowInterior * 3 < interiorCount && nibFrom == nil
        if shadowTestValid {
            for i in 0..<valid where shadowRun[i] { wide[i] = false }
        }
        // The body: wide stations, continuous along the bar. Within the bar response a short break in wideness
        // (≤ 1.5 px) is bridged by any wide segment ≥ 1 px (a dark nib's base behind a light body's color
        // transition); a longer break — or a gap in the response itself, up to 12 px for weak light pens — only by
        // a sustained segment ≥ max(6 px, width/2). Short wide blips farther out (handwriting strokes crossing the
        // axis past the tip) never extend the body.
        var bodyEnd = -1
        var gap = 0
        var responseGapSinceBody = false
        var segment = 0
        var lastWasSustained = false
        var blank = 0
        let sustained = Int((max(6, w / 2) / step).rounded(.up))
        for i in 0..<valid {
            if response[i] >= floor {
                gap = 0
            } else {
                gap += 1
                if gap > 24 { break }
                if bodyEnd >= 0 && gap > 2 { responseGapSinceBody = true }
            }
            // Bare desk (response near the noise level) for 2 px past the body: the pen has ended; whatever lies
            // beyond (the next line of handwriting) is a separate stroke.
            blank = response[i] < 0.6 * floor ? blank + 1 : 0
            if bodyEnd >= 0 && blank >= 4 { break }
            if wide[i] {
                segment += 1
                // Directly continuing segments always extend the body.
                if bodyEnd >= 0 && i == bodyEnd + 1 {
                    bodyEnd = i
                    if segment >= sustained { lastWasSustained = true }
                    continue
                }
                let contiguous =
                    bodyEnd >= 0 && lastWasSustained && i - segment - bodyEnd <= 3 && !responseGapSinceBody
                if bodyEnd < 0 ? segment >= 4 : (segment >= (contiguous ? 2 : sustained)) {
                    bodyEnd = i
                    lastWasSustained = segment >= sustained
                    responseGapSinceBody = false
                }
            } else {
                segment = 0
            }
        }
        guard bodyEnd >= 0 else { return nil }
        let bodyEndS = lo + Double(bodyEnd) * step
        // 2. End of the bar response just past the body: the nib (or an ink line continuing from it).
        let nibMax = max(6, maxNibFraction * bodyEndS)
        let first = max(0, bodyEnd - 4)
        let searchEnd = min(valid - 1, bodyEnd + Int((nibMax + 10) / step))
        // The level of "still pen" comes from past the body end (a dark nib behind a light body, or just past a
        // color marker band at `nibFrom`, has its own, often much weaker, contrast).
        let levelStart = max(first, min(searchEnd, nibFrom.map { Int(($0 - lo) / step) } ?? (bodyEnd + 1)))
        var peak: Float = 0
        for i in levelStart...max(levelStart, min(searchEnd, bodyEnd + Int(nibMax / step))) {
            peak = max(peak, response[i])
        }
        let threshold = max(floor * 1.2, 0.3 * peak)
        var last = -1
        gap = 0
        for i in first...searchEnd {
            // The pen's cast shadow continuing past the nib ends the pen.
            if shadowTestValid && shadowRun[i] && i > bodyEnd && last >= 0 { break }
            if response[i] >= threshold {
                last = i
                gap = 0
            } else if last >= 0 {
                gap += 1
                if gap > 4 { break }
            }
        }
        guard last >= 0 else { return nil }
        // Half-contrast crossing of the final drop, relative to the level just behind it.
        var top = last
        var k = max(levelStart, last - 6)
        while k <= last {
            if response[k] > response[top] { top = k }
            k += 1
        }
        let halfLevel = response[top] / 2
        var tipIndex = Double(last) + 0.5
        k = top
        // The drop lies just past the last pen station; a cast shadow there counts as no pen.
        func level(_ i: Int) -> Float { shadowTestValid && shadowRun[i] && i > bodyEnd ? 0 : response[i] }
        while k + 1 < valid && k <= last + 40 {
            if level(k + 1) < halfLevel {
                let t = Double((level(k) - halfLevel) / max(level(k) - level(k + 1), 1e-3))
                tipIndex = Double(k) + min(max(t, 0), 1)
                break
            }
            k += 1
        }
        // 3. Ink line continuing from the tip — only when the width test held along most of the body.
        var bodyStations = 0
        var wideStations = 0
        for i in 0...bodyEnd where response[i] >= floor {
            bodyStations += 1
            if wide[i] { wideStations += 1 }
        }
        let widthReliable = wideStations * 10 >= bodyStations * 6
        let pastBody = lo + tipIndex * step - bodyEndS
        if nibFrom == nil && !widthInformative && colorBody {
            // A thin colored body ended at its color change, i.e. at the dark nib's base: allow one nib length.
            let nibCap = max(5, 0.1 * bodyEndS + 2)
            if pastBody > nibCap { tipIndex = Double(bodyEnd) + nibCap / step }
        } else if nibFrom == nil && widthReliable && pastBody > max(4.5, (longNib ? 3 : 0.55) * w) {
            // Only a genuinely thin continuation is ink; a partly wide one means the body end came too early.
            let lastIndex = min(valid - 1, Int(tipIndex))
            var sum: Float = 0
            for i in bodyEnd...max(bodyEnd, lastIndex) { sum += wideness[i] }
            let meanWideness = sum / Float(max(1, lastIndex - bodyEnd + 1))
            if meanWideness < Self.thinContinuation { tipIndex = Double(bodyEnd) + min(max(0.2 * w, 1), 3) / step }
        }
        let s = lo + tipIndex * step
        let latIndex = max(0, min(valid - 1, Int(tipIndex) - 1))
        return (line.point(s, lateral: bestLat[latIndex]), s, Double(response[latIndex]), line.point(bodyEndS))
    }
}
