import DeskNotesCore
import ImageIO

/// How the analysis image is padded and oriented before Vision sees it (see `VisionInputGeometry`).
public struct VisionInputPreparation: Sendable, Equatable {
    /// Neutral canvas added below the frame, as a fraction of the frame height (the user's side of the desk, where
    /// the wrist usually is).
    public var padBottom: Double
    /// Neutral canvas added on the left and on the right, each as a fraction of the frame width.
    public var padSides: Double
    /// Hand Vision the padded image with orientation `.down` (rotated 180°): the fingers then point up.
    public var rotate180: Bool

    /// Creates a preparation; the defaults are the configuration measured on real Desk View recordings.
    public init(padBottom: Double = 0.8, padSides: Double = 0.25, rotate180: Bool = true) {
        self.padBottom = padBottom
        self.padSides = padSides
        self.rotate180 = rotate180
    }

    /// No padding, no rotation: Vision sees the frame as is.
    public static let none = VisionInputPreparation(padBottom: 0, padSides: 0, rotate180: false)
}

/// Pixel layout of the padded Vision input and the exact mapping of Vision points back to the original frame.
///
/// The original `imageWidth × imageHeight` frame sits at the top of a `paddedWidth × paddedHeight` canvas, `padLeft`
/// pixels from its left edge (the same on the right) with `padBottom` pixels below it. Vision is run on that canvas
/// with `orientation`, so its normalized, bottom-left-origin results are relative to the canvas as oriented.
public struct VisionInputGeometry: Sendable, Equatable {
    /// Original frame width in pixels.
    public let imageWidth: Int
    /// Original frame height in pixels.
    public let imageHeight: Int
    /// Pixels of padding on each of the left and right sides.
    public let padLeft: Int
    /// Pixels of padding below the frame.
    public let padBottom: Int
    /// Whether Vision is told the canvas is rotated 180° (`.down`).
    public let rotate180: Bool

    /// Geometry for an `imageWidth × imageHeight` frame prepared with `preparation` (padding rounded to whole pixels;
    /// negative or non-finite fractions count as 0).
    public init(imageWidth: Int, imageHeight: Int, preparation: VisionInputPreparation) {
        func pixels(_ fraction: Double, of size: Int) -> Int {
            guard fraction.isFinite, fraction > 0 else { return 0 }
            return Int((fraction * Double(size)).rounded())
        }
        self.imageWidth = imageWidth
        self.imageHeight = imageHeight
        padLeft = pixels(preparation.padSides, of: imageWidth)
        padBottom = pixels(preparation.padBottom, of: imageHeight)
        rotate180 = preparation.rotate180
    }

    /// Identity geometry: Vision points map exactly as `HandPoseDetector.imagePoint(fromVision:)` (old paths).
    public static let identity = VisionInputGeometry(imageWidth: 1, imageHeight: 1, preparation: .none)

    /// Width of the canvas handed to Vision.
    public var paddedWidth: Int { imageWidth + 2 * padLeft }
    /// Height of the canvas handed to Vision.
    public var paddedHeight: Int { imageHeight + padBottom }
    /// Orientation passed to Vision with the canvas.
    public var orientation: CGImagePropertyOrientation { rotate180 ? .down : .up }

    /// Vision point (normalized, bottom-left origin, relative to the padded canvas as oriented) → image space of the
    /// original frame (normalized, top-left origin). Not clamped: joints Vision places in the padding land outside
    /// [0, 1] and are kept.
    public func imagePoint(fromVision x: Double, _ y: Double) -> Vec2 {
        // 1. Undo the orientation (still bottom-left origin): a 180° turn maps (u, v) → (1 - u, 1 - v).
        let u = rotate180 ? 1 - x : x
        let v = rotate180 ? 1 - y : y
        // 2. The one y flip, into top-left canvas space.
        let canvas = HandPoseDetector.imagePoint(fromVision: u, v)
        // 3. Remove the padding: canvas pixels → original-frame pixels → normalized.
        let px = canvas.x * Double(paddedWidth) - Double(padLeft)
        let py = canvas.y * Double(paddedHeight)
        return Vec2(px / Double(imageWidth), py / Double(imageHeight))
    }

    /// Inverse of `imagePoint(fromVision:)`: image space of the original frame → Vision point on the padded canvas.
    public func visionPoint(fromImage p: Vec2) -> Vec2 {
        let cx = (p.x * Double(imageWidth) + Double(padLeft)) / Double(paddedWidth)
        let cy = p.y * Double(imageHeight) / Double(paddedHeight)
        let u = cx
        let v = 1 - cy
        return rotate180 ? Vec2(1 - u, 1 - v) : Vec2(u, v)
    }
}
