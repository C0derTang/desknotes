import CoreGraphics
import DeskNotesCapture
import DeskNotesCore
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Accumulates engine output into a `CanvasDocument` the way the app does and renders it.
struct CanvasReplay {
    /// Canvas size in document points (the app's default view size); desk space maps onto it.
    static let canvasSize = Vec2(800, 600)
    static let penColor = RGBAColor.black
    static let penWidth = 3.0
    /// PNG pixels per canvas point (1600 px wide).
    static let pngScale = 2.0

    private(set) var document = CanvasDocument()
    private(set) var viewport = Viewport()
    private var inkOwned = false

    /// Applies one frame's ink and navigation events.
    mutating func add(_ output: TrackingOutput) {
        for event in output.ink {
            switch event {
            case .began:
                guard !inkOwned else { continue }
                inkOwned = true
            case .moved:
                guard inkOwned else { continue }
            case .ended:
                guard inkOwned else { continue }
                inkOwned = false
            }
            document.apply(
                event, viewport: viewport, viewSize: Self.canvasSize, color: Self.penColor, width: Self.penWidth)
        }
        for event in output.navigation { viewport.apply(event, viewSize: Self.canvasSize) }
    }

    /// Commits any stroke still in progress (the recording ended mid-stroke).
    mutating func finish() {
        document.endStroke()
        inkOwned = false
    }

    /// The document with the in-progress stroke included, for intermediate snapshots.
    var snapshot: CanvasDocument {
        var copy = document
        copy.endStroke()
        return copy
    }

    /// Writes `doc` to `path` as SVG or PNG by extension.
    static func write(_ doc: CanvasDocument, to path: String) throws {
        let url = URL(fileURLWithPath: path)
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        if url.pathExtension.lowercased() == "svg" {
            try Data(SVGExport.svg(for: doc, size: canvasSize).utf8).write(to: url)
        } else {
            try writePNG(render(doc), to: url)
        }
    }

    /// Renders strokes on a white page (identity viewport).
    static func render(_ doc: CanvasDocument) throws -> CGImage {
        let w = Int(canvasSize.x * pngScale)
        let h = Int(canvasSize.y * pngScale)
        guard
            let ctx = CGContext(
                data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { throw RecordingError.imageEncodingFailed }
        ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
        // Top-left pixel coordinates.
        ctx.translateBy(x: 0, y: Double(h))
        ctx.scaleBy(x: pngScale, y: -pngScale)
        ctx.setLineCap(.round)
        ctx.setLineJoin(.round)
        for stroke in doc.strokes {
            guard let first = stroke.points.first else { continue }
            let c = stroke.color
            let color = CGColor(red: c.r, green: c.g, blue: c.b, alpha: c.a)
            if stroke.points.count == 1 {
                let r = first.width / 2
                ctx.setFillColor(color)
                ctx.fillEllipse(
                    in: CGRect(x: first.position.x - r, y: first.position.y - r, width: 2 * r, height: 2 * r))
            } else {
                ctx.setStrokeColor(color)
                ctx.setLineWidth(stroke.baseWidth)
                ctx.move(to: CGPoint(x: first.position.x, y: first.position.y))
                for p in stroke.points.dropFirst() { ctx.addLine(to: CGPoint(x: p.position.x, y: p.position.y)) }
                ctx.strokePath()
            }
        }
        guard let image = ctx.makeImage() else { throw RecordingError.imageEncodingFailed }
        return image
    }

    private static func writePNG(_ image: CGImage, to url: URL) throws {
        guard let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil)
        else { throw RecordingError.imageEncodingFailed }
        CGImageDestinationAddImage(dest, image, nil)
        guard CGImageDestinationFinalize(dest) else { throw RecordingError.imageEncodingFailed }
    }
}
