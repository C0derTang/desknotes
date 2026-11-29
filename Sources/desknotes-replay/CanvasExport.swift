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

    /// A tracked stroke is replaced by captured ink once this many captured pixels are credited to it.
    static let supersedeCredits = 6
    /// Tracked strokes not (yet) replaced by captured ink are drawn in this color when ink capture is on.
    static let previewColor = RGBAColor(r: 0.55, g: 0.65, b: 0.9, a: 1)

    private(set) var document = CanvasDocument()
    private(set) var viewport = Viewport()
    /// Captured ink (nil until ink capture reports any).
    private(set) var ink: CapturedInkLayer?
    /// Captured pixels credited per stroke (index into `document.strokes` = engine stroke ordinal).
    private(set) var credits: [Int: Int] = [:]
    private var inkOwned = false

    /// Strokes replaced by captured ink.
    var superseded: Set<Int> { Set(credits.filter { $0.value >= Self.supersedeCredits }.map(\.key)) }

    /// Applies one frame's ink and navigation events.
    mutating func add(_ output: TrackingOutput) {
        if let update = output.capturedInk {
            if ink == nil {
                // Desk space [0, 1]² lands where the view shows it now.
                ink = CapturedInkLayer(
                    color: Self.penColor, canvasMin: viewport.toCanvas(.zero),
                    canvasMax: viewport.toCanvas(Self.canvasSize))
            }
            ink?.apply(update)
            for (stroke, n) in update.strokeCredits { credits[stroke, default: 0] += n }
        }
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

    /// Writes the canvas (document plus captured ink, with replaced strokes hidden and the rest drawn as previews when
    /// there is captured ink) to `path` as SVG or PNG by extension.
    func write(to path: String, snapshot: Bool = false) throws {
        let doc = snapshot ? self.snapshot : document
        guard let ink else { return try Self.write(doc, to: path) }
        var preview = CanvasDocument()
        var hidden = superseded
        for (k, stroke) in doc.strokes.enumerated() {
            let first = stroke.points.first
            preview.beginStroke(
                at: first?.position ?? .zero, time: first?.time ?? 0, color: Self.previewColor, width: 1.5)
            for p in stroke.points.dropFirst() { preview.extendStroke(to: p.position, time: p.time) }
            preview.endStroke()
            if first == nil { hidden.insert(k) }
        }
        try Self.write(preview, ink: ink, hiding: hidden, to: path)
    }

    /// Writes `doc` to `path` as SVG or PNG by extension.
    static func write(_ doc: CanvasDocument, to path: String) throws {
        try write(doc, ink: nil, hiding: [], to: path)
    }

    /// Writes `doc` (minus the strokes in `hiding`) over the captured `ink` to `path`, SVG or PNG by extension.
    static func write(_ doc: CanvasDocument, ink: CapturedInkLayer?, hiding: Set<Int>, to path: String) throws {
        let url = URL(fileURLWithPath: path)
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        if url.pathExtension.lowercased() == "svg" {
            try Data(SVGExport.svg(for: doc, size: canvasSize, ink: ink, hiding: hiding).utf8).write(to: url)
        } else {
            try writePNG(render(doc, ink: ink, hiding: hiding), to: url)
        }
    }

    /// Renders captured ink and strokes on a white page (identity viewport).
    static func render(_ doc: CanvasDocument, ink: CapturedInkLayer? = nil, hiding: Set<Int> = []) throws -> CGImage {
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
        if let ink, let image = inkImage(ink) {
            // The raster is top-down; flip it back inside the y-down context.
            let rect = CGRect(
                x: ink.canvasMin.x, y: ink.canvasMin.y, width: ink.canvasMax.x - ink.canvasMin.x,
                height: ink.canvasMax.y - ink.canvasMin.y)
            ctx.saveGState()
            ctx.translateBy(x: 0, y: rect.minY + rect.maxY)
            ctx.scaleBy(x: 1, y: -1)
            ctx.interpolationQuality = .high
            ctx.draw(image, in: rect)
            ctx.restoreGState()
        }
        ctx.setLineCap(.round)
        ctx.setLineJoin(.round)
        for (index, stroke) in doc.strokes.enumerated() where !hiding.contains(index) {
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

    /// The ink raster as a premultiplied RGBA image in the layer's color.
    static func inkImage(_ ink: CapturedInkLayer) -> CGImage? {
        guard ink.width > 0, ink.height > 0 else { return nil }
        var bytes = [UInt8](repeating: 0, count: ink.width * ink.height * 4)
        let c = ink.color
        for i in 0..<(ink.width * ink.height) where ink.alpha[i] > 0 {
            let a = Double(ink.alpha[i]) / 255 * c.a
            bytes[i * 4] = UInt8((c.r * a * 255).rounded())
            bytes[i * 4 + 1] = UInt8((c.g * a * 255).rounded())
            bytes[i * 4 + 2] = UInt8((c.b * a * 255).rounded())
            bytes[i * 4 + 3] = UInt8((a * 255).rounded())
        }
        guard let provider = CGDataProvider(data: Data(bytes) as CFData) else { return nil }
        return CGImage(
            width: ink.width, height: ink.height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: ink.width * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
            provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
    }

    private static func writePNG(_ image: CGImage, to url: URL) throws {
        guard let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil)
        else { throw RecordingError.imageEncodingFailed }
        CGImageDestinationAddImage(dest, image, nil)
        guard CGImageDestinationFinalize(dest) else { throw RecordingError.imageEncodingFailed }
    }
}
