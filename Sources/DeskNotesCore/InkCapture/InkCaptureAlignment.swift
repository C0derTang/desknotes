import Foundation

extension InkCapture {
    /// This frame's alignment points: page structure samples (frozen log luma and its gradient per raster pixel) and
    /// where they fall in the frame at the drift they were gathered at, in small blocks.
    struct AlignPoints {
        /// Image pixel position at the gather drift, and image pixels per raster pixel along x and y (the tile's).
        var image: [Vec2] = []
        var jx: [Vec2] = []
        var jy: [Vec2] = []
        /// Log structure luma and its gradient (per raster pixel).
        var e: [Float] = []
        var gx: [Float] = []
        var gy: [Float] = []
        /// Page raster x (to split the points into a left and a right half).
        var u: [Float] = []
        /// Index of each block's first point (plus the total count at the end).
        var blockStart: [Int] = []
        /// The blocks the page-wide estimate uses (every k-th, within `maxAlignPoints` points), and their point count.
        var globalBlocks: [Int] = []
        var globalCount = 0
        /// Scratch: residuals of one evaluation (NaN = off-frame).
        var residual: [Float] = []

        var count: Int { e.count }
        var blockCount: Int { max(blockStart.count - 1, 0) }

        /// Drops the points from index `n` on.
        mutating func truncate(to n: Int) {
            image.removeLast(image.count - n)
            jx.removeLast(jx.count - n)
            jy.removeLast(jy.count - n)
            e.removeLast(e.count - n)
            gx.removeLast(gx.count - n)
            gy.removeLast(gy.count - n)
            u.removeLast(u.count - n)
        }

        /// Drops the points `suspects` (indices, ascending) that the frame reads darker than the structure by more than
        /// `margin` (log) below the brightest reading of their block, the points from `start` on.
        mutating func dropDark(_ suspects: [Int], from start: Int, luma: LumaImage, margin: Float) {
            func reading(_ i: Int) -> Float {
                let x = min(max(Int(image[i].x), 0), luma.width - 1)
                let y = min(max(Int(image[i].y), 0), luma.height - 1)
                return InkCapture.logTable[Int(luma.pixels[y * luma.width + x])] - e[i]
            }
            var brightest = -Float.infinity
            for i in start..<count { brightest = max(brightest, reading(i)) }
            for i in suspects.reversed() where reading(i) < brightest - margin {
                image.remove(at: i)
                jx.remove(at: i)
                jy.remove(at: i)
                e.remove(at: i)
                gx.remove(at: i)
                gy.remove(at: i)
                u.remove(at: i)
            }
        }

        mutating func removeAll() {
            image.removeAll(keepingCapacity: true)
            jx.removeAll(keepingCapacity: true)
            jy.removeAll(keepingCapacity: true)
            e.removeAll(keepingCapacity: true)
            gx.removeAll(keepingCapacity: true)
            gy.removeAll(keepingCapacity: true)
            u.removeAll(keepingCapacity: true)
            blockStart.removeAll(keepingCapacity: true)
            globalBlocks.removeAll(keepingCapacity: true)
            globalCount = 0
        }
    }

    /// A Lucas–Kanade solution: the shift and the normal matrix it solved (Σ g gᵀ) over `points` points.
    struct FineShift {
        var shift = Vec2.zero
        var sxx = 0.0
        var sxy = 0.0
        var syy = 0.0
        var points = 0
    }

    /// A jump candidate: the frame that found it, the absolute drift it proposes and its gain over what the fine step
    /// explains (1 − cost ratio).
    struct JumpCandidate {
        var frame: Int32
        var time: Double
        var target: Vec2
        var gain: Float
    }

    /// Log luma per 8-bit level (floored at 4).
    static let logTable: [Float] = (0...255).map { log(Float(max($0, 4))) }

    /// Alignment block edge (raster pixels) and the fewest points a block needs.
    static let alignBlock = 8
    static let minBlockPoints = 3

    /// A sudden mismatch: the frame's cost per point, after the fine step, at least this many times the recent level of
    /// the best alignment's (`stillLevel`, an average updated at `stillLevelRate` per frame, `unexplainedSlowdown`
    /// times slower while a sudden mismatch off any basin is not explained).
    static let jumpSurge: Float = 2
    static let stillLevelRate: Float = 0.1
    static let unexplainedSlowdown: Float = 10

    /// Basins: how much more shifting an alignment by `basinStep` raster pixels along x or y costs (the curvature). A
    /// jump candidate needs a curvature of at least `basinRatio`; the frame's own fine step is off any basin
    /// (misaligned by more than the structure is wide, so nothing fits) when its curvature's excess over 1 is below
    /// `basinShare` of the median excess over the last `curvatureWindow` frames without a sudden mismatch (real pages
    /// are blurrier than synthetic ones, and their basins shallower).
    static let basinStep = 2.0
    static let basinRatio: Float = 1.3
    static let basinShare = 0.15
    static let curvatureWindow = 31

    /// Jump candidates per frame (refined from the cheapest grid shifts at least `seedSpacing` raster pixels apart),
    /// kept when at most `candidateSpread` times the frame's best candidate's cost.
    static let jumpSeeds = 6
    static let seedSpacing = 6.0
    static let candidateSpread: Float = 3

    /// Anchor tiles: when a frame's points say little about x (below `anchorNeed`, their squared x gradients summed,
    /// each at most `anchorCap`), the `anchorTiles` other tiles whose structure says most about x (a margin, captured
    /// ink) add points too. Only points at least as steep along x as along y, and only their x gradient counts
    /// (captured ink also carries the lag the drift had in y when it was laid; y is the rules').
    static let anchorTiles = 2
    static let anchorNeed: Float = 0.3
    static let anchorCap: Float = 0.01

    /// Frame counts (`jumpWindow`, `doubtWindow`, `calmFrames`) are frames at 30 fps: each counts as `referenceStep`
    /// seconds of `FrameInput.timestamp`, so a slower camera waits as long (one frame's step is at most `maxFrameStep`;
    /// a timestamp that repeats or goes back counts as one `referenceStep`).
    static let referenceStep = 1.0 / 30
    static let maxFrameStep = 0.2

    /// A jump is applied once `jumpVotes` frames within the last `jumpWindow` found targets within `jumpAgreement`
    /// raster pixels of each other, with a total gain of at least `jumpScore` and at least `dominance` times that of
    /// the best cluster elsewhere. A candidate whose cost is flat along x (rules run across the page and fix only y:
    /// such a shift matches them and little else) does not vote, and its frame is not judged.
    static let jumpVotes = 3
    static let jumpScore: Float = 2
    static let jumpWindow = 8
    /// ... or within the last `doubtWindow` while in doubt (see `align`): a knock seen mostly on repeating rules yields
    /// a candidate only now and then.
    static let doubtWindow = 24
    static let jumpAgreement = 1.5
    static let dominance: Float = 1.5

    /// A frame whose own fine step is longer than `ownStep` raster pixels is judged on it (not on the smoothed drift)
    /// when the points left and right of their median agree on it within `splitTolerance`. Otherwise, when the two
    /// halves' own steps are at most `maxHalfGap` apart (the page bends a little), each half of the page is judged on
    /// its own step; else the frame is not judged.
    static let ownStep = 0.75
    static let splitTolerance = 0.3
    static let maxHalfGap = 1.5

    /// In-basin frames that clear a doubt about the registration (see `align`). Their basin is the adaptive one
    /// (`basinShare` of the usual excess), but never asked to be more than twice as sharp as the fixed `basinRatio`.
    /// A doubt no frame has supported (no shift `alignHysteresis` cheaper than the frame's own) lets the smoothed drift
    /// be judged against the current level rather than the one from before it (on a still page the hand and its shadow
    /// raise the cost, which no shift explains).
    static let calmFrames = 10
    static let calmExcess = 2 * Double(basinRatio - 1)

    /// Frames with too few points to check the registration keep the last verdict for this long (seconds), then are
    /// judged on the smoothed drift: on a blank page nothing may ever check it again.
    static let maxCarry = 0.3
    /// After this long (seconds) without a judged frame, on a frame with fewer than `littleStructure` points off
    /// captured ink (a blank page: nothing but the word itself can register it) and no jump candidate within
    /// `doubtWindow`, the mismatch is accepted as the norm, so capture does not stay off. The search goes on until a
    /// jump, or until the mismatch is gone.
    static let maxUnjudged = 1.0
    static let littleStructure = 150

    /// Largest |log residual| one alignment point contributes.
    static let alignResidualClamp: Float = 0.2

    /// Registers this frame with the page, before its tiles are judged; returns whether the page jumped (the next few
    /// frames settle) and whether the frame may be judged at all.
    ///
    /// Points: every other pixel of the `tiles` whose frozen structure (rules, margin, holes, old and captured ink) has
    /// a gradient, away from hands and the pen (`nearOccluders`), from the fresh ink around the pen (`pen`, page
    /// raster, within `freshRadius`) and from pixels showing ink not decided yet: without old ink, a few such points
    /// outweigh every rule, and the cheapest shift is whichever moves them off the fresh ink. Frames whose points say
    /// little about x add anchor tiles (see `anchorTiles`). The cost of a shift is the robust (clamped) sum of squared
    /// log-luma residuals frame − structure, each small block's mean residual removed (shadows and exposure scale luma,
    /// so they cancel in log).
    /// 1. Fine: `alignIterations` Lucas–Kanade steps δ = −A⁻¹ b (A = Σ g gᵀ, b = Σ g r), restricted to the directions
    ///    the points constrain (eigenvalue ≥ `minAlignEigen` per point: rules only fix the vertical), each at most a
    ///    pixel. What it explains (a slide, the page rocking by a pixel) is not a jump.
    /// 2. Coarse, on a sudden mismatch only: a grid of step 4 over ±`alignSearch`, refined by steps of 2 and 1 around
    ///    several of its cheapest shifts. A candidate is at least 2 pixels, at least `alignHysteresis` (and
    ///    `minJumpGain` per point) cheaper than what the fine step explains, and in a basin of its own. Every frame
    ///    votes for each of its candidates (handwriting, rules and a partial view can make a wrong shift the cheapest
    ///    on one frame); a jump is applied once enough frames agree (see `jumpVotes`). Frames with candidates not yet
    ///    confirmed are not judged, nor is a sudden mismatch whose fine step is off any basin (a knock not found yet).
    ///    Such a mismatch also raises a doubt: until a jump, a fitting registration or `calmFrames` frames in a basin
    ///    clear it, a frame is judged only on a registration that fits (a knock out of reach must not be judged half by
    ///    half on wrong steps, its false ink turning into page structure), and candidates count for longer (see
    ///    `doubtWindow`). A page with little structure is judged again after a while (see `maxUnjudged`).
    /// 3. The smoothed drift takes `fineGain` of the fine step. A frame whose own fine step is long (the page rocking,
    ///    or the drift lagging a slide) is judged on that step, or each half of the page on its own (see `ownStep`).
    mutating func align(
        tiles: [Int], frame: FrameInput, mapping: any DeskMapping, nearOccluders: Occluders, pen: Vec2?,
        freshRadius: Double
    ) -> (settle: Bool, judge: Bool) {
        let c = configuration
        frameShift = .zero
        frameSure = true
        let t = frame.timestamp
        let step = alignTime.map { t - $0 } ?? 0
        frameStep = step > 0 ? min(step, Self.maxFrameStep) : Self.referenceStep
        alignTime = t
        alignClock += frameStep
        guard c.alignSearch > 0 else { return (false, true) }
        gatherAlignPoints(
            tiles: tiles, frame: frame, mapping: mapping, nearOccluders: nearOccluders, pen: pen,
            freshRadius: freshRadius)
        let count = alignPoints.globalCount
        // Too few points to check the registration (a hand over most of the page): the frame keeps the last
        // frame's verdict on the smoothed drift (whether it was in doubt, and whether the drift fit), for `maxCarry`.
        guard count >= max(c.minAlignPoints, 1) else {
            carriedTime += frameStep
            if carriedTime > Self.maxCarry { doubting = false }
            return (false, true)
        }
        carriedTime = 0
        doubting = false
        let blocks = alignPoints.globalBlocks
        let luma = frame.luma
        let still = alignmentCost(.zero, blocks: blocks, luma: luma)
        let fine = fineShift(blocks: blocks, luma: luma).shift
        let fineCost = fine == .zero ? still : alignmentCost(fine, blocks: blocks, luma: luma)
        let explained = min(still, fineCost)
        let level = explained / Float(count)
        acceptMismatch(level: level)
        let sudden = level >= Self.jumpSurge * stillLevel
        // Whether the fine step lands in a basin, relative to how curved the cost usually is (real pages are blurrier
        // and their basins shallower than synthetic ones).
        let excess = Double(curvature(at: fine, cost: fineCost, blocks: blocks, luma: luma)) - 1
        let usual = recentCurvature.isEmpty ? 1 : recentCurvature.sorted()[recentCurvature.count / 2]
        let inBasin = !sudden || excess >= Self.basinShare * usual
        if !sudden {
            recentCurvature.append(excess)
            if recentCurvature.count > Self.curvatureWindow { recentCurvature.removeFirst() }
        }
        // A doubt: raised by a sudden mismatch off any basin (a knock the search may not have found), cleared by a
        // jump, by a frame whose own registration fits (see `fits`), or once `calmFrames` frames sit in a basin.
        // (At most `calmExcess`: right after writing the usual excess is high, from the fresh structure near the pen,
        // and would keep a calm, still page in doubt.)
        let calmBasin = excess >= min(Self.basinShare * usual, Self.calmExcess)
        if doubtLevel != nil, calmBasin {
            calmTime += frameStep
            if calmTime >= Double(Self.calmFrames) * Self.referenceStep - 1e-6 { doubtLevel = nil }
        }
        if sudden, !inBasin, doubtLevel == nil {
            doubtLevel = stillLevel
            doubtSupported = false
            calmTime = 0
        }
        halvesCost = .infinity
        flatDropped = false
        var bestCost = explained
        var candidates: [(d: Vec2, cost: Float)] = []
        if sudden || acceptedLevel != nil {
            let found = searchJumps(blocks: blocks, luma: luma, fine: fine, still: still, explained: explained)
            candidates = found.candidates
            bestCost = min(bestCost, found.best)
            if doubtLevel != nil, bestCost <= (1 - c.alignHysteresis) * explained { doubtSupported = true }
        }
        // The recent level follows the best alignment's cost, slowly while a sudden mismatch off any basin is
        // unexplained (a knock not yet found must not become the norm).
        let slow = sudden && candidates.isEmpty && !flatDropped && !inBasin
        let rate = slow ? Self.stillLevelRate / Self.unexplainedSlowdown : Self.stillLevelRate
        stillLevel += (bestCost / Float(count) - stillLevel) * rate
        if flatDropped, candidates.isEmpty, acceptedLevel == nil { return (false, false) }
        if !candidates.isEmpty {
            let jumped = vote(candidates, explained: explained)
            if jumped {
                doubtLevel = nil
                acceptedLevel = nil
            }
            // An accepted mismatch is judged while the search goes on.
            if jumped || acceptedLevel == nil { return (jumped, false) }
        }
        // How sure the frame's own fine step is: the points left and right of their median must agree on it.
        if fine.length > Self.ownStep {
            frameShift = fine
            frameSure = splitDisagreement(blocks: blocks, luma: luma) <= Self.splitTolerance
        }
        // While in doubt, a registration is used only if it fits: its cost back near the level from before the doubt,
        // or well below no change's — and the smoothed drift only in a basin. A fitting own (or per-half) step ends
        // the doubt.
        if let base = doubtLevel {
            let limit = Self.jumpSurge * base * Float(count)
            let enough = (1 - c.alignHysteresis) * still
            doubting = true
            let current = Self.jumpSurge * max(base, stillLevel) * Float(count)
            let unsupported = !doubtSupported && !sudden && explained <= current
            smoothFits = (explained <= limit || unsupported) && calmBasin
            ownFits = fineCost <= limit || fineCost <= enough
            halvesFit = halvesCost <= limit || halvesCost <= enough
            if frameShift != .zero, frameSure ? ownFits : (halves && halvesFit) { doubtLevel = nil }
        }
        // Fine tracking alone is noisy (a few tenths of a pixel per frame on a still page, more on real frames, whose
        // page also bends): smooth it.
        priorDrift = pageDrift
        let delta = fine * c.fineGain
        pageDrift += delta
        return (delta.length > c.settleStep, !(sudden && !inBasin))
    }

    /// Whether the registration `align` found may be judged on (on some tile at least).
    var registrationFits: Bool {
        guard frameShift != .zero else { return !doubting || smoothFits }
        return frameSure ? !doubting || ownFits : halves && (!doubting || halvesFit)
    }

    /// Where tile `t` lies in this frame (page → desk raster pixels) and whether it may be judged (see `align`).
    func tileRegistration(_ t: Int) -> (drift: Vec2, judge: Bool) {
        let fits = registrationFits
        guard frameShift != .zero else { return (pageDrift, fits) }
        // The frame's own step was measured from the drift before this frame's update.
        if frameSure { return (priorDrift + frameShift, fits) }
        guard fits else { return (pageDrift, false) }
        let x = (Double(t % tileColumns) + 0.5) * Double(configuration.tileSize)
        return (priorDrift + (x < splitX ? halfLeft : halfRight), true)
    }

    /// How much more shifting drift change `d` (costing `cost`) by `basinStep` costs (the larger of x and y).
    private mutating func curvature(at d: Vec2, cost: Float, blocks: [Int], luma: LumaImage) -> Float {
        let k = axisCurvature(at: d, cost: cost, blocks: blocks, luma: luma)
        return max(k.x, k.y)
    }

    /// How much more shifting drift change `d` (costing `cost`) by `basinStep` along x, and along y, costs.
    private mutating func axisCurvature(
        at d: Vec2, cost: Float, blocks: [Int], luma: LumaImage
    ) -> (x: Float, y: Float) {
        let s = Self.basinStep
        let x =
            (alignmentCost(d + Vec2(s, 0), blocks: blocks, luma: luma)
                + alignmentCost(d - Vec2(s, 0), blocks: blocks, luma: luma)) / 2
        let y =
            (alignmentCost(d + Vec2(0, s), blocks: blocks, luma: luma)
                + alignmentCost(d - Vec2(0, s), blocks: blocks, luma: luma)) / 2
        let c = max(cost, 1e-9)
        return (x / c, y / c)
    }

    /// Accepts a mismatch that has kept frames from being judged (see `maxUnjudged`); `level` is this frame's cost per
    /// point after the fine step.
    private mutating func acceptMismatch(level: Float) {
        if let accepted = acceptedLevel, level < Self.jumpSurge * accepted { acceptedLevel = nil }
        let window = Double(Self.doubtWindow) * Self.referenceStep
        let searching = recentJumps.last.map { alignClock - $0.time <= window } ?? false
        guard unjudgedTime > Self.maxUnjudged, structurePoints < Self.littleStructure, !searching else { return }
        acceptedLevel = acceptedLevel ?? stillLevel
        stillLevel = max(stillLevel, level)
        doubtLevel = nil
    }

    /// This frame's jump candidates, refined by Lucas–Kanade, and the cheapest cost found. The frame's own tiles are
    /// searched first, and the anchor tiles (see `anchorTiles`) join in only when those give no candidate: after a
    /// knock the pen or a hand may lie where an anchor would be found, and its few, strong points outweigh the rest.
    /// Costs are scaled to those of all `blocks` (`explained`).
    private mutating func searchJumps(
        blocks: [Int], luma: LumaImage, fine: Vec2, still: Float, explained: Float
    ) -> (candidates: [(d: Vec2, cost: Float)], best: Float) {
        let own = blocks.filter { $0 < firstAnchorBlock }
        let starts = alignPoints.blockStart
        func points(_ set: [Int]) -> Int { set.reduce(0) { $0 + starts[$1 + 1] - starts[$1] } }
        var sets = [blocks]
        if own.count < blocks.count, points(own) >= configuration.minAlignPoints { sets.insert(own, at: 0) }
        var candidates: [(d: Vec2, cost: Float)] = []
        var best = explained
        for (k, set) in sets.enumerated() where candidates.isEmpty {
            var setStill = still
            var setExplained = explained
            if k + 1 < sets.count {
                setStill = alignmentCost(.zero, blocks: set, luma: luma)
                setExplained = min(setStill, alignmentCost(fine, blocks: set, luma: luma))
            }
            let found = jumpCandidates(
                blocks: set, luma: luma, still: setStill, explained: setExplained, count: points(set))
            let scale = explained / max(setExplained, 1e-9)
            for candidate in found.candidates {
                var delta = candidate.d
                for _ in 0..<max(configuration.alignIterations, 0) {
                    let step = lucasKanadeStep(delta, blocks: set, luma: luma).step
                    delta += step
                    if step.length < 0.01 { break }
                }
                candidates.append((delta, candidate.cost * scale))
            }
            best = min(best, found.best * scale)
        }
        return (candidates, best)
    }

    /// The jump candidates `blocks` give (see `align`) and the cheapest cost found.
    private mutating func jumpCandidates(
        blocks: [Int], luma: LumaImage, still: Float, explained: Float, count: Int
    ) -> (candidates: [(d: Vec2, cost: Float)], best: Float) {
        let c = configuration
        let r = c.alignSearch
        var grid: [(d: Vec2, cost: Float)] = []
        for dy in Swift.stride(from: -r, through: r, by: 4) {
            for dx in Swift.stride(from: -r, through: r, by: 4) where dx != 0 || dy != 0 {
                let d = Vec2(Double(dx), Double(dy))
                grid.append((d, alignmentCost(d, blocks: blocks, luma: luma)))
            }
        }
        let enough = explained - max(c.alignHysteresis * explained, c.minJumpGain * Float(count))
        var seeds: [(d: Vec2, cost: Float)] = []
        for g in grid.sorted(by: { $0.cost < $1.cost }) where g.cost < still {
            guard seeds.count < Self.jumpSeeds else { break }
            if seeds.allSatisfy({ $0.d.distance(to: g.d) >= Self.seedSpacing }) { seeds.append(g) }
        }
        var candidates: [(d: Vec2, cost: Float)] = []
        var bestCost = explained
        for seed in seeds {
            var best = seed
            for spacing in [2.0, 1.0] {
                let center = best.d
                for dy in -1...1 {
                    for dx in -1...1 where dx != 0 || dy != 0 {
                        let d = center + Vec2(Double(dx), Double(dy)) * spacing
                        let cost = alignmentCost(d, blocks: blocks, luma: luma)
                        if cost < best.cost { best = (d, cost) }
                    }
                }
            }
            bestCost = min(bestCost, best.cost)
            if best.d.length >= 2, best.cost <= enough { candidates.append(best) }
        }
        // Not much worse than the frame's best one, and in a basin of its own (a wrong shift is on the plateau where
        // nothing fits: moving it changes little).
        candidates.removeAll { $0.cost > Self.candidateSpread * bestCost }
        var kept: [(d: Vec2, cost: Float)] = []
        for candidate in candidates {
            let k = axisCurvature(at: candidate.d, cost: candidate.cost, blocks: blocks, luma: luma)
            guard max(k.x, k.y) >= Self.basinRatio else { continue }
            if k.x < Self.basinRatio {
                flatDropped = true
                continue
            }
            kept.append(candidate)
        }
        return (kept, bestCost)
    }

    /// Adds this frame's candidates to the recent ones and applies a jump once a cluster of them wins (see
    /// `jumpVotes`); returns whether it did.
    private mutating func vote(_ candidates: [(d: Vec2, cost: Float)], explained: Float) -> Bool {
        let now = frameNumber
        let nowTime = alignClock
        let frames = doubtLevel == nil && acceptedLevel == nil ? Self.jumpWindow : Self.doubtWindow
        let window = Double(frames) * Self.referenceStep + 1e-6
        recentJumps.removeAll { nowTime - $0.time > window }
        for candidate in candidates {
            let gain = 1 - candidate.cost / max(explained, 1e-9)
            recentJumps.append(JumpCandidate(frame: now, time: nowTime, target: pageDrift + candidate.d, gain: gain))
        }
        // Clusters of agreeing targets (one per frame), scored by their total gain.
        var winner: (members: Int, score: Float, center: Vec2)?
        var clusters: [(score: Float, center: Vec2)] = []
        for anchor in recentJumps {
            var agreeing: [JumpCandidate] = []
            for e in recentJumps where e.target.distance(to: anchor.target) <= Self.jumpAgreement {
                if let i = agreeing.firstIndex(where: { $0.frame == e.frame }) {
                    let closer = e.target.distance(to: anchor.target) < agreeing[i].target.distance(to: anchor.target)
                    if closer { agreeing[i] = e }
                } else {
                    agreeing.append(e)
                }
            }
            let score = agreeing.reduce(Float(0)) { $0 + $1.gain }
            let center = agreeing.reduce(Vec2.zero) { $0 + $1.target } / Double(max(agreeing.count, 1))
            clusters.append((score, center))
            if score > (winner?.score ?? -Float.infinity) { winner = (agreeing.count, score, center) }
        }
        guard let best = winner, best.members >= Self.jumpVotes else { return false }
        // The strongest rival: the best cluster centered away from the winner's.
        var rival: Float = 0
        for cluster in clusters where cluster.center.distance(to: best.center) > 2 * Self.jumpAgreement {
            rival = max(rival, cluster.score)
        }
        guard best.score >= Self.jumpScore, best.score >= Self.dominance * rival else { return false }
        pageDrift = best.center
        recentJumps.removeAll()
        return true
    }

    /// The fine shifts of the points left and right of their median (`splitX`, page raster x) into `halfLeft` and
    /// `halfRight` (`halves` when both constrain at least one direction; along a direction a half does not constrain,
    /// the whole frame's step); returns how far apart they are along the directions both constrain (infinite when a
    /// half constrains nothing).
    private mutating func splitDisagreement(blocks: [Int], luma: LumaImage) -> Double {
        halves = false
        guard blocks.count >= 4 else { return 0 }
        let xs = blocks.map { alignPoints.u[alignPoints.blockStart[$0]] }.sorted()
        let median = xs[xs.count / 2]
        var left: [Int] = []
        var right: [Int] = []
        for b in blocks {
            if alignPoints.u[alignPoints.blockStart[b]] < median { left.append(b) } else { right.append(b) }
        }
        let a = fineShift(blocks: left, luma: luma)
        let b = fineShift(blocks: right, luma: luma)
        guard a.points > 0, b.points > 0 else { return .infinity }
        let minEigen = configuration.minAlignEigen
        let ea = Self.eigen(a.sxx, a.sxy, a.syy)
        let eb = Self.eigen(b.sxx, b.sxy, b.syy)
        let ta = minEigen * Double(a.points)
        let tb = minEigen * Double(b.points)
        guard ea.l1 >= ta, eb.l1 >= tb else { return .infinity }
        let fullA = ea.l2 >= ta
        let fullB = eb.l2 >= tb
        let l = fullA ? a.shift : a.shift + ea.v2 * frameShift.dot(ea.v2)
        let r = fullB ? b.shift : b.shift + eb.v2 * frameShift.dot(eb.v2)
        if l.distance(to: r) <= Self.maxHalfGap {
            splitX = Double(median)
            halfLeft = l
            halfRight = r
            halves = true
            if doubtLevel != nil {
                halvesCost = alignmentCost(l, blocks: left, luma: luma) + alignmentCost(r, blocks: right, luma: luma)
            }
        }
        let d = a.shift - b.shift
        if fullA && fullB { return d.length }
        // One of them constrains a single direction: compare along it.
        return abs(d.dot(fullA ? eb.v1 : ea.v1))
    }

    /// Eigenvalues (descending) and unit eigenvectors of the symmetric matrix [[xx, xy], [xy, yy]].
    static func eigen(_ xx: Double, _ xy: Double, _ yy: Double) -> (l1: Double, v1: Vec2, l2: Double, v2: Vec2) {
        let trace = xx + yy
        let det = xx * yy - xy * xy
        let disc = max(trace * trace / 4 - det, 0).squareRoot()
        let l1 = trace / 2 + disc
        let l2 = trace / 2 - disc
        var v1 = Vec2(xy, l1 - xx)
        if v1.length < 1e-12 { v1 = xx >= yy ? Vec2(1, 0) : Vec2(0, 1) }
        v1 = v1.normalized
        return (l1, v1, l2, v1.perpendicular)
    }

    /// Lucas–Kanade from no change over `blocks` (see `align`).
    private mutating func fineShift(blocks: [Int], luma: LumaImage) -> FineShift {
        var result = FineShift()
        for _ in 0..<max(configuration.alignIterations, 0) {
            let step = lucasKanadeStep(result.shift, blocks: blocks, luma: luma)
            result.shift += step.step
            result.sxx = step.sxx
            result.sxy = step.sxy
            result.syy = step.syy
            result.points = step.points
            if step.step.length < 0.01 { break }
        }
        return result
    }

    /// Collects this frame's alignment points (see `align`) from `tiles`, and from anchor tiles when those say little
    /// about x (see `anchorTiles`); the page-wide estimate uses at most `maxAlignPoints` of them (every k-th block).
    private mutating func gatherAlignPoints(
        tiles: [Int], frame: FrameInput, mapping: any DeskMapping, nearOccluders: Occluders, pen: Vec2?,
        freshRadius: Double
    ) {
        alignPoints.removeAll()
        firstAnchorBlock = .max
        structurePoints = 0
        let c = configuration
        let w = rasterW
        let h = rasterH
        let size = c.tileSize
        let imageSize = frame.image.size
        let fresh2 = freshRadius * freshRadius
        let penX = pen?.x ?? -1e9
        let penY = pen?.y ?? -1e9
        let minGradient = c.minAlignGradient
        let table = Self.logTable
        let ink = inkAlpha
        let spell = Int32(c.pendingFrames)
        let inkMargin = -log(c.newRatio)
        var suspects: [Int] = []
        for (k, t) in (tiles + anchorTiles(excluding: tiles)).enumerated() {
            // Anchor tiles come after the frame's own, and only when those say little about x.
            let anchor = k >= tiles.count
            if k == tiles.count {
                if xEvidence(from: 0) >= Self.anchorNeed { break }
                firstAnchorBlock = alignPoints.blockStart.count
            }
            let first = alignPoints.count
            let x0 = (t % tileColumns) * size
            let y0 = (t / tileColumns) * size
            let x1 = min(x0 + size, w)
            let y1 = min(y0 + size, h)
            func image(_ x: Double, _ y: Double) -> Vec2 {
                let desk = Vec2((x + pageDrift.x) / Double(w), (y + pageDrift.y) / Double(h))
                return mapping.imagePoint(fromDesk: desk) * imageSize
            }
            let c00 = image(Double(x0), Double(y0))
            let jx = (image(Double(x0 + size), Double(y0)) - c00) / Double(size)
            let jy = (image(Double(x0), Double(y0 + size)) - c00) / Double(size)
            let box = (c00, c00 + jx * Double(size), c00 + jy * Double(size), c00 + (jx + jy) * Double(size))
            let lo = Vec2(
                min(min(box.0.x, box.1.x), min(box.2.x, box.3.x)), min(min(box.0.y, box.1.y), min(box.2.y, box.3.y)))
            let hi = Vec2(
                max(max(box.0.x, box.1.x), max(box.2.x, box.3.x)), max(max(box.0.y, box.1.y), max(box.2.y, box.3.y)))
            let occ = nearOccluders.near(lo, hi)
            let open = occ.isEmpty
            // Points are grouped in small blocks, each with its own mean residual removed: a block is small enough
            // that illumination (hand shadows, the lamp's falloff) is about constant over it.
            let block = Self.alignBlock
            pixels.withUnsafeBufferPointer { px in
                for by in Swift.stride(from: y0, to: y1, by: block) {
                    for bx in Swift.stride(from: x0, to: x1, by: block) {
                        let start = alignPoints.count
                        suspects.removeAll(keepingCapacity: true)
                        for y in Swift.stride(from: max(by, 1), to: min(by + block, y1, h - 1), by: 2) {
                            for x in Swift.stride(from: max(bx, 1), to: min(bx + block, x1, w - 1), by: 2) {
                                let ex = Double(x) + 0.5 - penX
                                let ey = Double(y) + 0.5 - penY
                                guard ex * ex + ey * ey > fresh2 else { continue }
                                let g = y * w + x
                                let s0 = px[g].structure
                                let sl = px[g - 1].structure
                                let sr = px[g + 1].structure
                                let su = px[g - w].structure
                                let sd = px[g + w].structure
                                guard s0 > 0, sl > 0, sr > 0, su > 0, sd > 0 else { continue }
                                let gx = (table[Int(sr)] - table[Int(sl)]) / 2
                                let gy = (table[Int(sd)] - table[Int(su)]) / 2
                                guard gx * gx + gy * gy >= minGradient * minGradient else { continue }
                                if anchor, abs(gx) < abs(gy) { continue }
                                // Ink being laid is not page structure yet: a pixel in a dark spell since it was last
                                // clean would pull the registration off its own page.
                                let state = px[g]
                                let dark = state.run > 0 || frameNumber - state.firstDark <= spell
                                let pending = state.clean != Self.unknown && state.firstDark > state.clean && dark
                                guard !pending || ink[g] > 0 else { continue }
                                let fx = Double(x - x0) + 0.5
                                let fy = Double(y - y0) + 0.5
                                let p = c00 + jx * fx + jy * fy
                                guard open || !occ.covers(p) else { continue }
                                alignPoints.image.append(p)
                                alignPoints.jx.append(jx)
                                alignPoints.jy.append(jy)
                                alignPoints.e.append(table[Int(s0)])
                                alignPoints.gx.append(gx)
                                alignPoints.gy.append(anchor ? 0 : gy)
                                alignPoints.u.append(Float(x) + 0.5)
                                // Nor is a pixel the pen visited since it was last clean and that the frame now reads
                                // as ink: undecided ink is only marked on judged frames.
                                if ink[g] == 0, state.clean != Self.unknown, state.visit > state.clean {
                                    suspects.append(alignPoints.count - 1)
                                }
                                let captured =
                                    ink[g] > 0 || ink[g - 1] > 0 || ink[g + 1] > 0 || ink[g - w] > 0 || ink[g + w] > 0
                                if !captured, !anchor { structurePoints += 1 }
                            }
                        }
                        if !suspects.isEmpty {
                            alignPoints.dropDark(suspects, from: start, luma: frame.luma, margin: inkMargin)
                        }
                        if alignPoints.count - start >= Self.minBlockPoints {
                            alignPoints.blockStart.append(start)
                        } else {
                            alignPoints.truncate(to: start)
                        }
                    }
                }
            }
            let evidence = xEvidence(from: first)
            if open || evidence > tileXEvidence[t] { tileXEvidence[t] = evidence }
        }
        let total = alignPoints.count
        alignPoints.blockStart.append(total)
        // The page-wide estimate keeps every k-th block to stay within the budget.
        let limit = max(c.maxAlignPoints, 1)
        let step = total > limit ? (total + limit - 1) / limit : 1
        for k in Swift.stride(from: 0, to: alignPoints.blockCount, by: step) {
            alignPoints.globalBlocks.append(k)
            alignPoints.globalCount += alignPoints.blockStart[k + 1] - alignPoints.blockStart[k]
        }
        if alignPoints.residual.count < total {
            alignPoints.residual = [Float](repeating: 0, count: total)
        }
    }

    /// How much the alignment points from index `first` on say about x: their squared x gradients, each at most
    /// `anchorCap`.
    private func xEvidence(from first: Int) -> Float {
        var sum: Float = 0
        for g in alignPoints.gx[first...] { sum += min(g * g, Self.anchorCap) }
        return sum
    }

    /// The `anchorTiles` tiles (not in `excluding`) whose structure said most about x when they were last gathered.
    private func anchorTiles(excluding: [Int]) -> [Int] {
        var best: [Int] = []
        for t in tileXEvidence.indices where tileXEvidence[t] > 0 {
            if best.count == Self.anchorTiles, tileXEvidence[t] <= tileXEvidence[best[best.count - 1]] { continue }
            if excluding.contains(t) { continue }
            let at = best.firstIndex { tileXEvidence[$0] < tileXEvidence[t] } ?? best.count
            best.insert(t, at: at)
            if best.count > Self.anchorTiles { best.removeLast() }
        }
        return best
    }

    /// Residuals log(frame) − structure − block mean of the points of `blocks` into `alignPoints.residual` (NaN
    /// off-frame), at drift change `d` (from the gather drift).
    private mutating func alignmentResiduals(_ d: Vec2, blocks: [Int], luma: LumaImage) {
        let iw = luma.width
        let ih = luma.height
        let maxX = Double(iw - 1)
        let maxY = Double(ih - 1)
        let table = Self.logTable
        let starts = alignPoints.blockStart
        luma.pixels.withUnsafeBufferPointer { px in
            for k in blocks {
                var sum: Float = 0
                var n = 0
                for i in starts[k]..<starts[k + 1] {
                    let p = alignPoints.image[i] + alignPoints.jx[i] * d.x + alignPoints.jy[i] * d.y
                    let ix = p.x - 0.5
                    let iy = p.y - 0.5
                    guard ix >= 0, iy >= 0, ix <= maxX, iy <= maxY else {
                        alignPoints.residual[i] = .nan
                        continue
                    }
                    let xa = Int(ix)
                    let ya = Int(iy)
                    let xb = min(xa + 1, iw - 1)
                    let yb = min(ya + 1, ih - 1)
                    let tx = Float(ix - Double(xa))
                    let ty = Float(iy - Double(ya))
                    let a = Float(px[ya * iw + xa])
                    let b = Float(px[ya * iw + xb])
                    let cc = Float(px[yb * iw + xa])
                    let dd = Float(px[yb * iw + xb])
                    let top = a + (b - a) * tx
                    let bottom = cc + (dd - cc) * tx
                    let value = top + (bottom - top) * ty
                    let r = table[min(Int(value + 0.5), 255)] - alignPoints.e[i]
                    alignPoints.residual[i] = r
                    sum += r
                    n += 1
                }
                guard n > 0 else { continue }
                let mean = sum / Float(n)
                for i in starts[k]..<starts[k + 1] where !alignPoints.residual[i].isNaN {
                    alignPoints.residual[i] -= mean
                }
            }
        }
    }

    /// Robust alignment cost of `blocks` at drift change `d`: Σ min(r², clamp²), off-frame points at the clamp.
    private mutating func alignmentCost(_ d: Vec2, blocks: [Int], luma: LumaImage) -> Float {
        alignmentResiduals(d, blocks: blocks, luma: luma)
        let clamp2 = Self.alignResidualClamp * Self.alignResidualClamp
        let starts = alignPoints.blockStart
        var cost: Float = 0
        for k in blocks {
            for i in starts[k]..<starts[k + 1] {
                let r = alignPoints.residual[i]
                cost += r.isNaN ? clamp2 : min(r * r, clamp2)
            }
        }
        return cost
    }

    /// One Lucas–Kanade step of `blocks` from drift change `d` (see `align`), with the normal matrix it solved.
    private mutating func lucasKanadeStep(_ d: Vec2, blocks: [Int], luma: LumaImage) -> (
        step: Vec2, points: Int, sxx: Double, sxy: Double, syy: Double
    ) {
        alignmentResiduals(d, blocks: blocks, luma: luma)
        let clamp = Self.alignResidualClamp
        let starts = alignPoints.blockStart
        var sxx = 0.0
        var sxy = 0.0
        var syy = 0.0
        var sxr = 0.0
        var syr = 0.0
        var n = 0
        for k in blocks {
            for i in starts[k]..<starts[k + 1] {
                let raw = alignPoints.residual[i]
                guard !raw.isNaN else { continue }
                let r = Double(min(max(raw, -clamp), clamp))
                let gx = Double(alignPoints.gx[i])
                let gy = Double(alignPoints.gy[i])
                sxx += gx * gx
                sxy += gx * gy
                syy += gy * gy
                sxr += gx * r
                syr += gy * r
                n += 1
            }
        }
        guard n > 0 else { return (.zero, 0, 0, 0, 0) }
        let e = Self.eigen(sxx, sxy, syy)
        let b = Vec2(sxr, syr)
        let minEigen = configuration.minAlignEigen * Double(n)
        var step = Vec2.zero
        if e.l1 >= minEigen { step -= e.v1 * (e.v1.dot(b) / e.l1) }
        if e.l2 >= minEigen { step -= e.v2 * (e.v2.dot(b) / e.l2) }
        let length = step.length
        if length > 1 { step /= length }
        return (step, n, sxx, sxy, syy)
    }
}
