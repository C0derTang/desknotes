import CoreGraphics
import DeskNotesCore
import Foundation
import Testing

@testable import DeskNotesCapture

@Suite struct PaperDetectorTests {
    private let width = 960
    private let height = 720

    /// Renders a brown background with an optional white quad given in image space (top-left origin).
    private func render(quad: [Vec2]?) -> CGImage {
        let ctx = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        ctx.setFillColor(CGColor(red: 0.36, green: 0.23, blue: 0.12, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        if let quad {
            ctx.setFillColor(CGColor(red: 0.96, green: 0.96, blue: 0.94, alpha: 1))
            ctx.beginPath()
            for (i, p) in quad.enumerated() {
                let pt = CGPoint(x: p.x * Double(width), y: (1 - p.y) * Double(height))
                if i == 0 { ctx.move(to: pt) } else { ctx.addLine(to: pt) }
            }
            ctx.closePath()
            ctx.fillPath()
        }
        return ctx.makeImage()!
    }

    private func maxError(_ got: [Vec2], _ want: [Vec2]) -> Double {
        var worst = 0.0
        for i in 0..<4 {
            let d = (got[i] - want[i]) * Vec2(Double(width), Double(height))
            worst = max(worst, d.length / Double(width))
        }
        return worst
    }

    @Test func detectsRotatedPaper() throws {
        let truth = [Vec2(0.28, 0.2), Vec2(0.72, 0.28), Vec2(0.66, 0.84), Vec2(0.24, 0.74)]
        let found = try PaperDetector().detect(in: render(quad: truth))
        let corners = try #require(found)
        #expect(corners.count == 4)
        let err = maxError(corners, truth)
        print("PaperDetector rotated max corner error: \(err * 100)% of frame width")
        #expect(err < 0.015)
    }

    @Test func detectsAxisAlignedPaper() throws {
        let truth = [Vec2(0.2, 0.15), Vec2(0.8, 0.15), Vec2(0.8, 0.85), Vec2(0.2, 0.85)]
        let corners = try #require(try PaperDetector().detect(in: render(quad: truth)))
        let err = maxError(corners, truth)
        #expect(err < 0.015)
    }

    @Test func detectsViaBGRAImage() throws {
        let truth = [Vec2(0.2, 0.15), Vec2(0.8, 0.15), Vec2(0.8, 0.85), Vec2(0.2, 0.85)]
        let bgra = try #require(PixelBufferConversion.bgraImage(from: render(quad: truth), width: nil))
        let corners = try #require(try PaperDetector().detect(in: bgra))
        let err = maxError(corners, truth)
        #expect(err < 0.015)
    }

    @Test func noPaperReturnsNil() throws {
        let found = try PaperDetector().detect(in: render(quad: nil))
        #expect(found == nil)
    }
}
