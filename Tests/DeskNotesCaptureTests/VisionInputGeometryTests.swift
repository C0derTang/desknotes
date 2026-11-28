import CoreVideo
import DeskNotesCore
import Foundation
import Testing
import Vision

@testable import DeskNotesCapture

private let samplePoints: [Vec2] = [
    Vec2(0, 0), Vec2(1, 0), Vec2(0, 1), Vec2(1, 1), Vec2(0.5, 0.5), Vec2(0.13, 0.71), Vec2(0.92, 0.08),
    // Outside the frame (e.g. an extrapolated wrist below the bottom edge): must survive the round trip.
    Vec2(0.5, 1.4), Vec2(-0.2, 1.7), Vec2(1.25, 0.3),
]

private func distance(_ a: Vec2, _ b: Vec2) -> Double { (a - b).length }

private func geometry(_ prep: VisionInputPreparation) -> VisionInputGeometry {
    VisionInputGeometry(imageWidth: 960, imageHeight: 720, preparation: prep)
}

private func expectRoundTrip(_ g: VisionInputGeometry) {
    for p in samplePoints {
        let v = g.visionPoint(fromImage: p)
        let back = g.imagePoint(fromVision: v.x, v.y)
        #expect(distance(back, p) < 1e-12, "round trip \(p) -> \(v) -> \(back)")
    }
}

@Suite struct VisionInputGeometryTests {
    @Test func defaultsMatchMeasuredConfiguration() {
        let prep = VisionInputPreparation()
        #expect(prep.padBottom == 0.8)
        #expect(prep.padSides == 0.25)
        #expect(prep.rotate180)
        let g = geometry(prep)
        #expect(g.padLeft == 240)
        #expect(g.padBottom == 576)
        #expect(g.paddedWidth == 1440)
        #expect(g.paddedHeight == 1296)
        #expect(g.orientation == .down)
    }

    @Test func noPaddingNoRotationIsTheOldMapping() {
        for g in [VisionInputGeometry.identity, geometry(.none)] {
            #expect(g.orientation == .up)
            for p in samplePoints {
                let old = HandPoseDetector.imagePoint(fromVision: p.x, p.y)
                let new = g.imagePoint(fromVision: p.x, p.y)
                #expect(distance(old, new) < 1e-12)
            }
            expectRoundTrip(g)
        }
    }

    @Test func paddingOnly() {
        let g = geometry(VisionInputPreparation(padBottom: 0.8, padSides: 0.25, rotate180: false))
        // Frame top-left corner sits 240 px into the 1440-wide canvas, at its top (Vision y = 1).
        let topLeft = g.imagePoint(fromVision: 240.0 / 1440, 1)
        #expect(distance(topLeft, Vec2(0, 0)) < 1e-12)
        // Frame bottom-right corner: canvas pixel (1200, 720) of 1440 × 1296.
        let bottomRight = g.imagePoint(fromVision: 1200.0 / 1440, 1 - 720.0 / 1296)
        #expect(distance(bottomRight, Vec2(1, 1)) < 1e-12)
        // Canvas bottom-centre lies in the padding, 0.8 frame heights below the frame: kept, not clamped.
        let below = g.imagePoint(fromVision: 0.5, 0)
        #expect(distance(below, Vec2(0.5, 1.8)) < 1e-12)
        expectRoundTrip(g)
    }

    @Test func rotationOnly() {
        let g = geometry(VisionInputPreparation(padBottom: 0, padSides: 0, rotate180: true))
        #expect(g.orientation == .down)
        // Upright (as Vision sees it) bottom-left = buffer top-right; the y flip and the turn cancel in y.
        let p = g.imagePoint(fromVision: 0.2, 0.3)
        #expect(distance(p, Vec2(0.8, 0.3)) < 1e-12)
        let corner = g.imagePoint(fromVision: 0, 0)
        #expect(distance(corner, Vec2(1, 0)) < 1e-12)
        expectRoundTrip(g)
    }

    @Test func paddingAndRotation() {
        let g = geometry(VisionInputPreparation())
        // Frame top-left: canvas pixel (240, 0), i.e. Vision (240/1440, 1) before the turn, (1 - that) after it.
        let topLeft = g.imagePoint(fromVision: 1 - 240.0 / 1440, 0)
        #expect(distance(topLeft, Vec2(0, 0)) < 1e-12)
        let bottomRight = g.imagePoint(fromVision: 1 - 1200.0 / 1440, 720.0 / 1296)
        #expect(distance(bottomRight, Vec2(1, 1)) < 1e-12)
        // Vision's upright top edge is the canvas bottom: deep in the padding below the frame.
        let below = g.imagePoint(fromVision: 0.5, 1)
        #expect(distance(below, Vec2(0.5, 1.8)) < 1e-12)
        expectRoundTrip(g)
    }

    @Test func paddingRoundsToWholePixelsAndIgnoresInvalidFractions() {
        let g = VisionInputGeometry(
            imageWidth: 961, imageHeight: 721, preparation: VisionInputPreparation(padBottom: 0.5, padSides: 0.1))
        #expect(g.padLeft == 96)
        #expect(g.padBottom == 361)
        expectRoundTrip(g)
        let bad = VisionInputGeometry(
            imageWidth: 960, imageHeight: 720, preparation: VisionInputPreparation(padBottom: -1, padSides: .nan))
        #expect(bad.padLeft == 0)
        #expect(bad.padBottom == 0)
    }
}

/// 960×720 frame in the padding colour (so the frame edge is invisible on the canvas) with an off-centre white
/// rectangle (image-space corners `rect`).
private func rectangleFrame(_ rect: (x0: Double, y0: Double, x1: Double, y1: Double)) -> BGRAImage {
    let w = 960
    let h = 720
    var px = [UInt8](repeating: 255, count: w * h * 4)
    for y in 0..<h {
        for x in 0..<w {
            let nx = (Double(x) + 0.5) / Double(w)
            let ny = (Double(y) + 0.5) / Double(h)
            let inside = nx >= rect.x0 && nx < rect.x1 && ny >= rect.y0 && ny < rect.y1
            let i = (y * w + x) * 4
            let fill = HandPoseDetector.paddingFill
            px[i] = inside ? 240 : fill.b
            px[i + 1] = inside ? 245 : fill.g
            px[i + 2] = inside ? 245 : fill.r
        }
    }
    return BGRAImage(width: w, height: h, pixels: px)
}

@Suite struct PaddedCanvasTests {
    @Test func canvasHoldsFrameAtTopWithNeutralPadding() throws {
        let image = rectangleFrame((0.1, 0.1, 0.3, 0.3))
        let g = VisionInputGeometry(imageWidth: 960, imageHeight: 720, preparation: VisionInputPreparation())
        let buffer = try HandPoseDetector.makeCanvas(g)
        #expect(CVPixelBufferGetWidth(buffer) == 1440)
        #expect(CVPixelBufferGetHeight(buffer) == 1296)
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        let base = try #require(CVPixelBufferGetBaseAddress(buffer))
        let stride = CVPixelBufferGetBytesPerRow(buffer)
        HandPoseDetector.blit(image, into: base, stride: stride, geometry: g)
        let bytes = base.assumingMemoryBound(to: UInt8.self)
        func pixel(_ x: Int, _ y: Int) -> [UInt8] { (0..<4).map { bytes[y * stride + x * 4 + $0] } }
        let fill = HandPoseDetector.paddingFill
        let padding: [UInt8] = [fill.b, fill.g, fill.r, 255]
        #expect(pixel(10, 10) == padding)
        #expect(pixel(1430, 300) == padding)
        #expect(pixel(700, 1200) == padding)
        // Frame pixel (x, y) lands at canvas (x + 240, y).
        for (x, y) in [(0, 0), (150, 100), (959, 719), (500, 400)] {
            let i = (y * 960 + x) * 4
            #expect(pixel(x + 240, y) == Array(image.pixels[i..<(i + 4)]))
        }
    }

    /// Padded canvas holding `image`, laid out per `g`.
    private func canvas(_ image: BGRAImage, _ g: VisionInputGeometry) throws -> CVPixelBuffer {
        let buffer = try HandPoseDetector.makeCanvas(g)
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        let base = try #require(CVPixelBufferGetBaseAddress(buffer))
        HandPoseDetector.blit(image, into: base, stride: CVPixelBufferGetBytesPerRow(buffer), geometry: g)
        return buffer
    }

    /// Corners of the most confident rectangle Vision finds in `buffer` seen with `orientation` (Vision space).
    private func rectangleCorners(_ buffer: CVPixelBuffer, _ orientation: CGImagePropertyOrientation) throws -> [Vec2] {
        let request = VNDetectRectanglesRequest()
        request.minimumSize = 0.1
        try VNImageRequestHandler(cvPixelBuffer: buffer, orientation: orientation).perform([request])
        let rect = try #require(request.results?.first)
        return [rect.topLeft, rect.topRight, rect.bottomRight, rect.bottomLeft].map { Vec2(Double($0.x), Double($0.y)) }
    }

    /// Pins the SDK semantics the mapping relies on: Vision results for orientation `.down` are relative to the
    /// canvas turned 180°, i.e. the same as running `.up` on a pixel-rotated copy.
    @Test func downOrientationEqualsPixelRotation() throws {
        let g = VisionInputGeometry(imageWidth: 960, imageHeight: 720, preparation: VisionInputPreparation())
        let buffer = try canvas(rectangleFrame((0.12, 0.18, 0.48, 0.66)), g)
        let w = CVPixelBufferGetWidth(buffer)
        let h = CVPixelBufferGetHeight(buffer)
        var out: CVPixelBuffer?
        let attributes = [kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any]()] as CFDictionary
        CVPixelBufferCreate(nil, w, h, kCVPixelFormatType_32BGRA, attributes, &out)
        let rotated = try #require(out)
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        CVPixelBufferLockBaseAddress(rotated, [])
        let src = try #require(CVPixelBufferGetBaseAddress(buffer)).assumingMemoryBound(to: UInt32.self)
        let dst = try #require(CVPixelBufferGetBaseAddress(rotated)).assumingMemoryBound(to: UInt32.self)
        let srcRow = CVPixelBufferGetBytesPerRow(buffer) / 4
        let dstRow = CVPixelBufferGetBytesPerRow(rotated) / 4
        for y in 0..<h {
            for x in 0..<w { dst[(h - 1 - y) * dstRow + (w - 1 - x)] = src[y * srcRow + x] }
        }
        CVPixelBufferUnlockBaseAddress(rotated, [])
        CVPixelBufferUnlockBaseAddress(buffer, .readOnly)

        let viaOrientation = try rectangleCorners(buffer, .down)
        let viaPixels = try rectangleCorners(rotated, .up)
        let size = Vec2(Double(w), Double(h))
        for (a, b) in zip(viaOrientation, viaPixels) {
            let error = distance(a * size, b * size)
            // The rectangle detector itself wobbles by a few pixels between buffers (measured <= 8.4 px); a different
            // convention (no turn, or a mirror) would put corners hundreds of pixels apart.
            #expect(error < 12)
        }
    }

    /// Real Vision on the padded (and rotated) canvas: rectangle corners mapped back must land on the drawn
    /// rectangle. An asymmetric pad and an off-centre rectangle make any missing or doubled flip/turn/offset show up
    /// as an error of 100+ px.
    @Test func visionResultsMapBackOntoTheFrame() throws {
        let truth = (x0: 0.12, y0: 0.18, x1: 0.48, y1: 0.66)
        let image = rectangleFrame(truth)
        let expected = [
            Vec2(truth.x0, truth.y0), Vec2(truth.x1, truth.y0), Vec2(truth.x1, truth.y1), Vec2(truth.x0, truth.y1),
        ]
        let preparations = [
            VisionInputPreparation(), .none, VisionInputPreparation(padBottom: 0.8, padSides: 0.25, rotate180: false),
        ]
        for prep in preparations {
            let g = VisionInputGeometry(imageWidth: 960, imageHeight: 720, preparation: prep)
            let corners = try rectangleCorners(canvas(image, g), g.orientation).map {
                g.imagePoint(fromVision: $0.x, $0.y)
            }
            // Corner order depends on orientation; match each expected corner to its nearest detection (pixels).
            var worst = 0.0
            for e in expected {
                let nearest = corners.map { distance(($0 - e) * Vec2(960, 720), .zero) }.min() ?? .infinity
                worst = max(worst, nearest)
            }
            // Vision's own rectangle corners are only good to a few canvas pixels (measured <= 7.2 px here).
            #expect(worst < 10)
        }
    }

    @Test func emptySceneYieldsNoHandsOnPaddedPath() throws {
        let image = rectangleFrame((0.1, 0.1, 0.3, 0.3))
        let detector = HandPoseDetector()
        #expect(try detector.detect(in: image).isEmpty)
        // A second, differently sized frame rebuilds the canvas.
        let small = BGRAImage(width: 64, height: 48, pixels: [UInt8](repeating: 90, count: 64 * 48 * 4))
        #expect(try detector.detect(in: small).isEmpty)
    }
}
