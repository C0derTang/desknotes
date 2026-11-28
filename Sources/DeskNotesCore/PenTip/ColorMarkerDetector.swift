import Foundation

/// Locates a colored marker band on the pen near its tip (user-chosen color), for maximum tip accuracy.
///
/// Pixels are classified by hue distance to the marker color (with minimum saturation and value), which is
/// insensitive to shading, shadows and blur with neutral surroundings. Only an ROI is scanned: around the prior
/// when given, else around the hand's grip, else (without a hand only) the whole frame. With a hand, only blobs
/// within 1.5 palm sizes of the grip count, so a red object elsewhere is ignored. Each search runs at 1/4
/// resolution (every other pixel and row), then at full resolution around the coarse hit; the largest connected
/// blob wins, and a blob below `minArea` widens the search. With a hand, the tip is found by following the pen
/// axis (grip → blob) past the blob's leading edge to the end of the nib; without a hand, the blob centroid is
/// returned.
public struct ColorMarkerDetector {
    /// Marker color (8-bit RGB).
    public var color: (r: UInt8, g: UInt8, b: UInt8)
    /// Maximum hue difference for a marker pixel, as a fraction of the 120° between primaries.
    public var tolerance: Double

    /// Creates a detector for `color` with hue `tolerance` (e.g. 0.12 = ±14.4°).
    public init(color: (r: UInt8, g: UInt8, b: UInt8), tolerance: Double) {
        self.color = color
        self.tolerance = tolerance
    }

    /// Finds the marker. `prior` = expected tip position in image space (e.g. last frame's), or nil.
    public func locate(_ frame: FrameInput, hand: HandObservation?, prior: Vec2?) -> PenTipEstimate? {
        locateDetailed(frame, hand: hand, prior: prior)?.estimate
    }

    // MARK: - Implementation

    /// ROI radius around a prior, in palm sizes (or px when there is no hand).
    static let priorRadiusPalms = 0.7
    static let priorRadiusPixels = 90.0
    /// ROI radius around the grip, in palm sizes.
    static let handRadiusPalms = 1.5
    /// Minimum blob area in full-resolution pixels.
    static let minArea = 5

    struct Result {
        var estimate: PenTipEstimate
        /// Blob area in full-resolution pixels.
        var area: Double
    }

    struct Blob {
        var area = 0
        var sum = Vec2.zero
        var pixels: [Vec2] = []
        var centroid: Vec2 { sum / Double(max(area, 1)) }
    }

    func locateDetailed(_ frame: FrameInput, hand: HandObservation?, prior: Vec2?) -> Result? {
        let size = frame.image.size
        let palm = hand.flatMap { HandMetrics.palmSize($0, imageSize: size) }
        let grip = hand.flatMap { PenGeometry.gripPoint($0, imageSize: size) }
        return frame.image.pixels.withUnsafeBufferPointer { buffer -> Result? in
            guard let base = buffer.baseAddress else { return nil }
            let sampler = RGBSampler(base: base, width: frame.image.width, height: frame.image.height)
            // With a hand, only blobs near its grip count (a red object elsewhere is not the pen's marker), and
            // there is no full-frame search; the caller falls back to the trace.
            func plausible(_ b: Blob) -> Bool {
                guard let grip, let palm else { return true }
                return b.centroid.distance(to: grip) <= Self.handRadiusPalms * palm
            }
            var blob: Blob?
            if let prior {
                let radius = palm.map { $0 * Self.priorRadiusPalms } ?? Self.priorRadiusPixels
                let p = frame.toPixels(prior)
                blob = find(sampler, center: p, radius: radius, target: p).flatMap { plausible($0) ? $0 : nil }
            }
            if blob == nil, let grip, let palm {
                // Expect the marker a little way out from the grip along the pen-direction guess.
                let target = hand.flatMap { PenGeometry.directionGuess($0, grip: grip, imageSize: size) }.map {
                    grip + $0 * (0.6 * palm)
                }
                blob = find(sampler, center: grip, radius: palm * Self.handRadiusPalms, target: target).flatMap {
                    plausible($0) ? $0 : nil
                }
            }
            if blob == nil && grip == nil {
                let full = Vec2(Double(frame.image.width), Double(frame.image.height))
                blob = find(sampler, center: full / 2, radius: full.length)
            }
            guard let blob else { return nil }
            return makeEstimate(sampler, frame: frame, blob: blob, grip: grip, palm: palm)
        }
    }

    private func makeEstimate(_ sampler: RGBSampler, frame: FrameInput, blob: Blob, grip: Vec2?, palm: Double?)
        -> Result?
    {
        let centroid = blob.centroid
        let areaConfidence = min(1, Double(blob.area) / 40)
        guard let grip, let palm, centroid.distance(to: grip) > 0.1 * palm else {
            let estimate = PenTipEstimate(
                position: frame.toNormalized(centroid), confidence: 0.5 * areaConfidence, source: .colorMarker)
            return Result(estimate: estimate, area: Double(blob.area))
        }
        let u = (centroid - grip).normalized
        let normal = u.perpendicular
        var front = -Double.infinity
        var minLat = Double.infinity
        var maxLat = -Double.infinity
        for p in blob.pixels {
            let d = p - grip
            front = max(front, d.dot(u))
            let lat = d.dot(normal)
            minLat = min(minLat, lat)
            maxLat = max(maxLat, lat)
        }
        front += 0.5
        let lateral = (centroid - grip).dot(normal)
        let line = PenLine(origin: grip + normal * lateral, direction: u)
        let width = max(maxLat - minLat + 1, 3)
        var tipS = front
        if let end = PenGeometry.locateTip(
            sampler, line: line, interiorFrom: front - 6, approximateEnd: front + 3, width: width,
            nibFrom: front + 0.5),
            end.distance > front - 1
        {
            tipS = end.distance
        }
        let tip = line.point(tipS)
        let estimate = PenTipEstimate(
            position: frame.toNormalized(tip), confidence: 0.4 + 0.6 * areaConfidence, source: .colorMarker,
            axis: -u)
        return Result(estimate: estimate, area: Double(blob.area))
    }

    /// Coarse search at 1/4 resolution (every other pixel and row), then full resolution around the coarse hit.
    private func find(_ sampler: RGBSampler, center: Vec2, radius: Double, target: Vec2? = nil) -> Blob? {
        guard let coarse = largestBlob(sampler, center: center, radius: radius, step: 2, target: target)
        else { return nil }
        let c = coarse.centroid
        let extent = coarse.pixels.reduce(0) { max($0, $1.distance(to: c)) }
        // Too small to be the marker: nil, so the caller widens the search.
        guard let blob = largestBlob(sampler, center: c, radius: extent + 8, step: 1), blob.area >= Self.minArea
        else { return nil }
        return blob
    }

    /// Largest 4-connected blob of marker-colored pixels inside the disc ROI, sampled every `step` pixels.
    private func largestBlob(
        _ sampler: RGBSampler, center: Vec2, radius: Double, step: Int, target: Vec2? = nil
    ) -> Blob? {
        let x0 = max(0, Int(center.x - radius))
        let y0 = max(0, Int(center.y - radius))
        let x1 = min(sampler.width - 1, Int(center.x + radius))
        let y1 = min(sampler.height - 1, Int(center.y + radius))
        guard x1 > x0, y1 > y0 else { return nil }
        let cols = (x1 - x0) / step + 1
        let rows = (y1 - y0) / step + 1
        let classifier = MarkerClassifier(color: color, tolerance: tolerance)
        let r2 = radius * radius
        var mask = [UInt8](repeating: 0, count: cols * rows)
        for row in 0..<rows {
            let y = y0 + row * step
            let dy = Double(y) + 0.5 - center.y
            for col in 0..<cols {
                let x = x0 + col * step
                let dx = Double(x) + 0.5 - center.x
                guard dx * dx + dy * dy <= r2 else { continue }
                if classifier.matches(sampler.pixel(x, y)) { mask[row * cols + col] = 1 }
            }
        }
        var best: Blob?
        var blobs: [Blob] = []
        var stack: [Int] = []
        let cell = Double(step * step)
        for start in 0..<mask.count where mask[start] == 1 {
            var blob = Blob()
            mask[start] = 2
            stack.append(start)
            while let i = stack.popLast() {
                let row = i / cols
                let col = i % cols
                let p = Vec2(Double(x0 + col * step) + 0.5, Double(y0 + row * step) + 0.5)
                blob.area += 1
                blob.sum += p
                blob.pixels.append(p)
                if col > 0 && mask[i - 1] == 1 {
                    mask[i - 1] = 2
                    stack.append(i - 1)
                }
                if col + 1 < cols && mask[i + 1] == 1 {
                    mask[i + 1] = 2
                    stack.append(i + 1)
                }
                if row > 0 && mask[i - cols] == 1 {
                    mask[i - cols] = 2
                    stack.append(i - cols)
                }
                if row + 1 < rows && mask[i + cols] == 1 {
                    mask[i + cols] = 2
                    stack.append(i + cols)
                }
            }
            blobs.append(blob)
        }
        // With a target (the predicted tip / a point along the pen), the nearest substantial blob wins (a red
        // object elsewhere loses even when larger); otherwise the largest. Pieces of one band (split by a
        // highlight) are small and lose to the band itself.
        let largest = blobs.map(\.area).max() ?? 0
        if let target {
            best = blobs.filter { $0.area * 10 >= largest * 3 }.min {
                $0.centroid.distance(to: target) < $1.centroid.distance(to: target)
            }
        } else {
            best = blobs.max { $0.area < $1.area }
        }
        guard var best else { return nil }
        best.area = Int((Double(best.area) * cell).rounded())
        best.sum *= cell
        return best
    }
}

/// Marker pixel test in hue / saturation / value. Hue survives shading, shadows and the blur that mixes a thin band
/// with a white body or paper (which only lowers saturation), where a pure chroma distance would fail.
struct MarkerClassifier {
    let hue: Float
    let maxHueDifference: Float
    let minSaturation: Float
    let minValue: Float

    /// `tolerance` is the hue difference as a fraction of the 120° between primaries (0.12 → ±14.4°), tight enough
    /// to reject skin and wood (~25–30° from red).
    init(color: (r: UInt8, g: UInt8, b: UInt8), tolerance: Double) {
        let c = SIMD3(Float(color.r), Float(color.g), Float(color.b))
        let hsv = Self.hsv(c)
        hue = hsv.h
        maxHueDifference = Float(tolerance) / 3
        minSaturation = max(0.2, 0.35 * hsv.s)
        minValue = max(40, 0.3 * hsv.v)
    }

    func matches(_ c: SIMD3<Float>) -> Bool {
        let v = c.max()
        guard v >= minValue, v - c.min() >= minSaturation * v else { return false }
        var d = abs(Self.hsv(c).h - hue)
        if d > 0.5 { d = 1 - d }
        return d <= maxHueDifference
    }

    /// Hue in [0, 1), saturation in [0, 1], value in 0...255.
    static func hsv(_ c: SIMD3<Float>) -> (h: Float, s: Float, v: Float) {
        let v = c.max()
        let m = c.min()
        let delta = v - m
        guard v > 0, delta > 1e-3 else { return (0, 0, v) }
        var h: Float
        if v == c.x {
            h = (c.y - c.z) / delta
        } else if v == c.y {
            h = 2 + (c.z - c.x) / delta
        } else {
            h = 4 + (c.x - c.y) / delta
        }
        h /= 6
        if h < 0 { h += 1 }
        return (h, delta / v, v)
    }
}
