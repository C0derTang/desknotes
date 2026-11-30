import DeskNotesCore
import Foundation

/// An RGB color with 8-bit channels.
public typealias SyntheticColor = (r: UInt8, g: UInt8, b: UInt8)

/// A pen held over (or touching) the desk.
public struct PenSpec: Sendable {
    /// Image space: where the tip is (projected) this frame.
    public var tip: Vec2
    /// Tip height above the desk in mm (0 = touching).
    public var height: Double
    /// Radians, direction in pixel space from the tip toward the grip.
    public var axisAngle: Double
    /// Visible pen length in pixels (tip → grip).
    public var length: Double
    /// Pen body diameter in pixels.
    public var bodyWidth: Double
    /// Body color (the conical nib is always drawn dark).
    public var bodyColor: SyntheticColor
    /// Optional colored band near the tip (for color-marker tracking).
    public var tipMarkerColor: SyntheticColor?
    /// Extra height of the grip end above the tip in mm (pen tilt). The grip's shadow is offset by
    /// `height + gripHeightAboveTip`, so at contact the shadow meets the tip and diverges toward the grip.
    public var gripHeightAboveTip: Double
    /// Pen body visible beyond the grip in pixels (rests over the thumb–index web, drawn on top of the hand).
    public var tailLength: Double
    /// Length of the dark conical nib in pixels; nil = 8% of `length` (a short ballpoint cone). Real gel pens
    /// taper over about 2–3 body widths.
    public var nibLength: Double?

    /// Creates a pen; defaults approximate a white ballpoint at 960×720 Desk View scale.
    public init(
        tip: Vec2, height: Double = 0, axisAngle: Double = 0.95, length: Double = 90, bodyWidth: Double = 16,
        bodyColor: SyntheticColor = (r: 228, g: 228, b: 222), tipMarkerColor: SyntheticColor? = nil,
        gripHeightAboveTip: Double = 25, tailLength: Double = 70, nibLength: Double? = nil
    ) {
        self.tip = tip
        self.height = height
        self.axisAngle = axisAngle
        self.length = length
        self.bodyWidth = bodyWidth
        self.bodyColor = bodyColor
        self.tipMarkerColor = tipMarkerColor
        self.gripHeightAboveTip = gripHeightAboveTip
        self.tailLength = tailLength
        self.nibLength = nibLength
    }

    /// Unit pixel-space direction from the tip toward the grip.
    public var axis: Vec2 { Vec2(cos(axisAngle), sin(axisAngle)) }

    /// Tip position in pixel space for an image of `imageSize` pixels.
    public func tipPixel(imageSize: Vec2) -> Vec2 { tip * imageSize }

    /// Grip position (thumb/index pinch) in pixel space for an image of `imageSize` pixels.
    public func gripPixel(imageSize: Vec2) -> Vec2 { tip * imageSize + axis * length }
}

/// Scene lighting.
public struct LightSpec: Sendable {
    /// Shadow offset direction in pixel space (normalized by the renderer).
    public var direction: Vec2
    /// Shadow displacement in pixels per mm of height above the desk.
    public var shadowPixelsPerMM: Double
    /// Shadow darkness in 0...1: desk brightness is multiplied by `1 - shadowStrength * coverage`.
    public var shadowStrength: Double
    /// Global illumination multiplier applied to every surface (1 = the nominal dim desk).
    public var ambient: Double
    /// Penumbra half-width growth per pixel of shadow offset (soft room light casts very soft hand shadows).
    public var penumbraPerPixel: Double

    /// Creates a light; the default casts shadows down-left (toward the user) like a lamp behind the laptop.
    public init(
        direction: Vec2 = Vec2(-0.6, 0.8), shadowPixelsPerMM: Double = 1.5, shadowStrength: Double = 0.45,
        ambient: Double = 1, penumbraPerPixel: Double = 0.08
    ) {
        self.direction = direction
        self.shadowPixelsPerMM = shadowPixelsPerMM
        self.shadowStrength = shadowStrength
        self.ambient = ambient
        self.penumbraPerPixel = penumbraPerPixel
    }
}

/// Desk surface appearance.
public enum DeskTexture: Sendable {
    /// Dim, low-contrast warm-brown wood with horizontal grain, darker toward the user (bottom).
    case wood(seed: UInt64)
    /// Near-white paper with a slight vignette.
    case paper
    /// Uniform gray.
    case plain(gray: UInt8)
    /// Pinkish-gray lined notebook paper (ruled lines ~25 px apart, slightly tilted, a red margin line at `marginX`
    /// px, 140–200 px from the left edge when nil), like the real Desk View recordings. The rules and margin move with
    /// `SceneSpec.deskOffset` (the page sliding under the hand).
    case linedPaper(seed: UInt64, marginX: Double? = nil)
    /// `paper` with faint ruled lines (≈ 1.5 px, 12 % darker) every `spacing` pixels and a red margin 90 px from the
    /// left; the rules move with `SceneSpec.deskOffset`.
    case ruledPaper(spacing: Double)
}

/// Hand poses the renderer can draw (always a right hand, back of the hand toward the camera).
public enum SyntheticHandPose: Sendable {
    /// Tripod writing grip: thumb and index tips pinch the pen's grip point.
    case penGrip
    /// Index finger extended, other fingers curled.
    case point
    /// Index and middle extended; `spread` = distance between their tips in units of hand length.
    case twoFinger(spread: Double)
    /// All fingers extended.
    case openPalm
    /// All fingers curled.
    case fist
}

/// One hand in a scene. `anchor` = wrist in image space; `rotation` = radians (positive turns clockwise on
/// screen; 0 = fingers pointing up, away from the user); `scale` = hand length (wrist → middle tip) in pixels.
public typealias SyntheticHandPlacement = (pose: SyntheticHandPose, anchor: Vec2, rotation: Double, scale: Double)

/// Everything needed to render one synthetic Desk View frame.
public struct SceneSpec: Sendable {
    /// Output size in pixels (default 960×720).
    public var size: (width: Int, height: Int)
    public var desk: DeskTexture
    public var light: LightSpec
    public var pen: PenSpec?
    public var hands: [SyntheticHandPlacement]
    /// Image space; already-drawn ink rendered dark on the desk.
    public var inkPolyline: [Vec2]
    /// Additional separate ink strokes (image space), so multi-stroke writing does not join strokes.
    public var inkStrokes: [[Vec2]]
    /// Gaussian sensor noise in 8-bit units.
    public var noiseSigma: Double
    /// Seed for the sensor noise.
    public var seed: UInt64
    /// Height of the hands above the desk for their shadows, in mm (a pen-grip hand also rises with the pen).
    public var handHeightMM: Double
    /// Optical blur (Gaussian sigma in pixels) applied before sensor noise; real Desk View frames are soft.
    public var blurSigma: Double
    /// Pixel-space displacement of the pen during the exposure, ending at its current position (motion blur).
    public var penMotion: Vec2
    /// Draw a pen-grip hand's index finger over the pen (real grips hide the pen under the index fingertip).
    public var penUnderIndexFinger: Bool
    /// Pixel-space offset of the page (ruled lines, margin and ink) — the paper sliding a few pixels under the hand.
    /// Hands, pen and shadows are not moved, nor are the non-ruled desk textures.
    public var deskOffset: Vec2
    /// Skin color of the hands (nil = the default medium tone, `SceneRenderer.skinColor`).
    public var skinColor: SyntheticColor?
    /// Extra skin capsules drawn (and shadowed) with the hands, under the pen: pixel-space segments with a radius in
    /// pixels (e.g. a middle finger the pen rests on).
    public var extraSkin: [(a: Vec2, b: Vec2, radius: Double)]
    /// Opacity of the ink strokes (0.92 = the usual pen; lower for faint ink).
    public var inkOpacity: Float = 0.92

    /// Creates a scene; defaults to an empty 960×720 wood desk under the default light.
    public init(
        size: (width: Int, height: Int) = (960, 720), desk: DeskTexture = .wood(seed: 1),
        light: LightSpec = LightSpec(), pen: PenSpec? = nil, hands: [SyntheticHandPlacement] = [],
        inkPolyline: [Vec2] = [], inkStrokes: [[Vec2]] = [], noiseSigma: Double = 2.5, seed: UInt64 = 0,
        handHeightMM: Double = 15, blurSigma: Double = 1, penMotion: Vec2 = .zero, penUnderIndexFinger: Bool = false,
        deskOffset: Vec2 = .zero, skinColor: SyntheticColor? = nil, extraSkin: [(a: Vec2, b: Vec2, radius: Double)] = []
    ) {
        self.size = size
        self.desk = desk
        self.light = light
        self.pen = pen
        self.hands = hands
        self.inkPolyline = inkPolyline
        self.inkStrokes = inkStrokes
        self.noiseSigma = noiseSigma
        self.seed = seed
        self.handHeightMM = handHeightMM
        self.blurSigma = blurSigma
        self.penMotion = penMotion
        self.penUnderIndexFinger = penUnderIndexFinger
        self.deskOffset = deskOffset
        self.skinColor = skinColor
        self.extraSkin = extraSkin
    }

    /// Image size in pixels as a vector.
    public var pixelSize: Vec2 { Vec2(Double(size.width), Double(size.height)) }
}

/// A rendered frame plus its ground truth.
public struct RenderedScene: Sendable {
    public var image: BGRAImage
    /// `image.luma()`, computed by the renderer alongside the image (pass it to `FrameInput`: converting in
    /// `FrameInput.init` is one of the slowest steps of a debug test run).
    public var luma: LumaImage
    /// Ground-truth landmarks (image space, top-left), consistent with the drawn hands; same order as the spec.
    public var hands: [HandObservation]
    /// Image space; with motion blur this is the end-of-exposure position (the leading end of the smear).
    public var trueTip: Vec2?
    /// Image space: where the tip's shadow falls (equals `trueTip` when the pen touches).
    public var trueTipShadow: Vec2?
    /// True when the pen tip is on the desk (`height <= 0`).
    public var penTouching: Bool

    /// Creates a rendered scene; `luma` defaults to `image.luma()`.
    public init(
        image: BGRAImage, luma: LumaImage? = nil, hands: [HandObservation], trueTip: Vec2?, trueTipShadow: Vec2?,
        penTouching: Bool
    ) {
        self.image = image
        self.luma = luma ?? image.luma()
        self.hands = hands
        self.trueTip = trueTip
        self.trueTipShadow = trueTipShadow
        self.penTouching = penTouching
    }

    /// The frame as the pipeline sees it at `timestamp`, with the rendered luma (`hands` defaults to the ground truth).
    public func frame(at timestamp: TimeInterval, hands: [HandObservation]? = nil) -> FrameInput {
        FrameInput(timestamp: timestamp, image: image, luma: luma, hands: hands ?? self.hands)
    }
}
