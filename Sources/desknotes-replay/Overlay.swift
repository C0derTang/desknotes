import CoreGraphics
import DeskNotesCapture
import DeskNotesCore
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Writes `frame` annotated with hand landmarks, the tip and the contact state as a PNG.
/// Border: red = contact down, green = up. Tip: filled when down, ring when up.
func writeOverlay(frame: FrameInput, output: TrackingOutput, to url: URL) throws {
    guard let base = PixelBufferConversion.cgImage(from: frame.image),
        let ctx = CGContext(
            data: nil, width: frame.image.width, height: frame.image.height, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue)
    else { throw RecordingError.imageEncodingFailed }
    let w = Double(frame.image.width)
    let h = Double(frame.image.height)
    ctx.draw(base, in: CGRect(x: 0, y: 0, width: w, height: h))
    // Flip so drawing uses top-left pixel coordinates.
    ctx.translateBy(x: 0, y: h)
    ctx.scaleBy(x: 1, y: -1)

    func point(_ p: Vec2) -> CGPoint { CGPoint(x: p.x * w, y: p.y * h) }
    for hand in frame.hands {
        ctx.setFillColor(CGColor(red: 0.1, green: 0.8, blue: 1, alpha: 1))
        for joint in hand.joints.values {
            let p = point(joint.location)
            ctx.fillEllipse(in: CGRect(x: p.x - 2.5, y: p.y - 2.5, width: 5, height: 5))
        }
        ctx.setStrokeColor(CGColor(red: 0.1, green: 0.8, blue: 1, alpha: 0.7))
        ctx.setLineWidth(1.5)
        for finger in Finger.allCases {
            let pts = finger.joints.compactMap { hand.point($0, minConfidence: 0) }
            guard pts.count > 1 else { continue }
            ctx.addLines(between: pts.map(point))
            ctx.strokePath()
        }
    }
    let down = output.contact.isDown
    let state =
        down ? CGColor(red: 1, green: 0.15, blue: 0.1, alpha: 1) : CGColor(red: 0.2, green: 0.9, blue: 0.3, alpha: 1)
    if let tip = output.tip {
        let p = point(tip.position)
        let r = CGRect(x: p.x - 7, y: p.y - 7, width: 14, height: 14)
        ctx.setFillColor(state)
        ctx.setStrokeColor(state)
        ctx.setLineWidth(2.5)
        if down { ctx.fillEllipse(in: r) } else { ctx.strokeEllipse(in: r) }
    }
    ctx.setStrokeColor(state)
    ctx.setLineWidth(6)
    ctx.stroke(CGRect(x: 0, y: 0, width: w, height: h))

    guard let image = ctx.makeImage(),
        let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil)
    else { throw RecordingError.imageEncodingFailed }
    CGImageDestinationAddImage(dest, image, nil)
    guard CGImageDestinationFinalize(dest) else { throw RecordingError.imageEncodingFailed }
}
