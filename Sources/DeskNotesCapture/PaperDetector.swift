import CoreGraphics
import DeskNotesCore
import Vision

/// Finds the sheet of paper (or desk rectangle) in a camera frame using Vision rectangle detection.
public struct PaperDetector {
    private let minimumAspect: Float
    private let minimumSize: Float
    private let quadratureTolerance: Float

    private static let analysisWidth = 640
    private static let minimumContrast = 15.0

    /// Creates a detector; `minimumAspect` is short/long side, `minimumSize` a fraction of the frame,
    /// `quadratureTolerance` the allowed corner-angle deviation from 90° in degrees.
    public init(minimumAspect: Float = 0.3, minimumSize: Float = 0.15, quadratureTolerance: Float = 30) {
        self.minimumAspect = minimumAspect
        self.minimumSize = minimumSize
        self.quadratureTolerance = quadratureTolerance
    }

    /// Image-space corners (top-left origin, ordered TL, TR, BR, BL) of the most plausible paper rectangle, or nil.
    public func detect(in cgImage: CGImage) throws -> [Vec2]? {
        guard let bgra = PixelBufferConversion.bgraImage(from: cgImage, width: Self.analysisWidth) else { return nil }
        return try detect(in: bgra)
    }

    /// Same as `detect(in: CGImage)` for an analysis-resolution `BGRAImage`.
    public func detect(in image: BGRAImage) throws -> [Vec2]? {
        guard let cg = PixelBufferConversion.cgImage(from: image) else { return nil }
        let request = VNDetectRectanglesRequest()
        request.maximumObservations = 5
        request.minimumAspectRatio = minimumAspect
        request.minimumSize = minimumSize
        request.quadratureTolerance = quadratureTolerance
        request.minimumConfidence = 0.3
        try VNImageRequestHandler(cgImage: cg, options: [:]).perform([request])

        let luma = image.luma()
        var best: (score: Double, corners: [Vec2])?
        for obs in request.results ?? [] {
            let raw = [obs.topLeft, obs.topRight, obs.bottomRight, obs.bottomLeft].map {
                Self.imagePoint(fromVision: $0)
            }
            guard let ordered = QuadGeometry.orderCorners(raw), QuadGeometry.isConvex(ordered) else { continue }
            let contrast = Self.contrast(of: ordered, in: luma)
            guard contrast >= Self.minimumContrast else { continue }
            let score = Self.area(ordered) * min(contrast, 100)
            if best == nil || score > best!.score { best = (score, ordered) }
        }
        return best?.corners
    }

    /// Vision point (bottom-left origin) → image space (top-left origin). The only y flip in this file.
    private static func imagePoint(fromVision p: CGPoint) -> Vec2 {
        Vec2(Double(p.x), 1 - Double(p.y))
    }

    private static func area(_ q: [Vec2]) -> Double {
        var a = 0.0
        for i in 0..<4 { a += q[i].cross(q[(i + 1) % 4]) }
        return abs(a) / 2
    }

    /// Mean luma inside the quad minus mean luma of a ring just outside it (pixel-space offsets).
    private static func contrast(of q: [Vec2], in luma: LumaImage) -> Double {
        let center = q.reduce(Vec2.zero, +) / 4
        let inside = gridMean(q, luma: luma, inset: 0.7, center: center)
        let ring = 1.0 + 0.12
        let outside = gridMean(q, luma: luma, inset: ring, center: center, edgesOnly: true)
        return inside - outside
    }

    /// Samples points on a scaled copy of the quad (scale about its center): its interior grid, or just its outline.
    private static func gridMean(
        _ q: [Vec2], luma: LumaImage, inset scale: Double, center: Vec2, edgesOnly: Bool = false
    ) -> Double {
        let pts = q.map { center + ($0 - center) * scale }
        var sum = 0.0
        var n = 0
        let steps = 12
        if edgesOnly {
            for i in 0..<4 {
                for s in 0..<steps {
                    let p = Vec2.lerp(pts[i], pts[(i + 1) % 4], (Double(s) + 0.5) / Double(steps))
                    guard p.x >= 0, p.x <= 1, p.y >= 0, p.y <= 1 else { continue }
                    sum += luma.sample(atNormalized: p)
                    n += 1
                }
            }
        } else {
            for r in 0..<steps {
                for c in 0..<steps {
                    let u = (Double(c) + 0.5) / Double(steps)
                    let v = (Double(r) + 0.5) / Double(steps)
                    let top = Vec2.lerp(pts[0], pts[1], u)
                    let bottom = Vec2.lerp(pts[3], pts[2], u)
                    sum += luma.sample(atNormalized: Vec2.lerp(top, bottom, v))
                    n += 1
                }
            }
        }
        return n > 0 ? sum / Double(n) : 0
    }
}
