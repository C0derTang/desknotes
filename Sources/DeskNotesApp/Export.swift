import AppKit
import DeskNotesCore
import SwiftUI
import UniformTypeIdentifiers

/// PNG and SVG export of the document (strokes and captured ink) through `NSSavePanel`.
@MainActor
enum Export {
    private static let margin = 32.0

    /// Canvas region to export (content plus a margin), nil when there is nothing.
    static func bounds(of doc: CanvasDocument) -> (lo: Vec2, hi: Vec2)? {
        guard let b = doc.exportBounds() else { return nil }
        return (b.min - Vec2(repeating: margin), b.max + Vec2(repeating: margin))
    }

    static func saveSVG(_ doc: CanvasDocument) {
        guard let (lo, hi) = bounds(of: doc) else { return }
        let svg = SVGExport.svg(canvasOf: doc, origin: lo, size: hi - lo)
        guard let url = askURL(name: "DeskNotes.svg", type: .svg) else { return }
        try? svg.write(to: url, atomically: true, encoding: .utf8)
    }

    static func savePNG(_ doc: CanvasDocument) {
        guard let (lo, hi) = bounds(of: doc) else { return }
        let size = hi - lo
        let (layers, shown) = doc.exportContent()
        let sheets = layers.compactMap { layer in
            CapturedInkRenderCache.image(layer).map {
                CapturedInkRenderCache.Sheet(canvasMin: layer.canvasMin, canvasMax: layer.canvasMax, image: $0)
            }
        }
        let content = Canvas { ctx, _ in
            ctx.fill(Path(CGRect(x: 0, y: 0, width: size.x, height: size.y)), with: .color(.white))
            let vp = Viewport(origin: lo, scale: 1)
            for sheet in sheets { CanvasRenderer.drawInk(sheet, in: &ctx, viewport: vp) }
            for s in shown { CanvasRenderer.draw(s, in: &ctx, viewport: vp) }
        }
        .frame(width: size.x, height: size.y)
        let renderer = ImageRenderer(content: content)
        renderer.scale = 2
        guard let cg = renderer.cgImage,
            let data = NSBitmapImageRep(cgImage: cg).representation(using: .png, properties: [:]),
            let url = askURL(name: "DeskNotes.png", type: .png)
        else { return }
        try? data.write(to: url)
    }

    private static func askURL(name: String, type: UTType) -> URL? {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = name
        panel.allowedContentTypes = [type]
        return panel.runModal() == .OK ? panel.url : nil
    }
}
