import AppKit
import DeskNotesCore
import SwiftUI
import UniformTypeIdentifiers

/// PNG and SVG export of the document through `NSSavePanel`.
@MainActor
enum Export {
    private static let margin = 32.0

    static func bounds(of doc: CanvasDocument) -> (lo: Vec2, hi: Vec2)? {
        var lo: Vec2?
        var hi: Vec2?
        for s in doc.strokes {
            guard let b = s.bounds else { continue }
            let pad = Vec2(repeating: s.baseWidth / 2)
            lo = lo.map { Vec2(min($0.x, b.min.x - pad.x), min($0.y, b.min.y - pad.y)) } ?? b.min - pad
            hi = hi.map { Vec2(max($0.x, b.max.x + pad.x), max($0.y, b.max.y + pad.y)) } ?? b.max + pad
        }
        guard let lo, let hi else { return nil }
        return (lo - Vec2(repeating: margin), hi + Vec2(repeating: margin))
    }

    static func saveSVG(_ doc: CanvasDocument) {
        guard let (lo, hi) = bounds(of: doc) else { return }
        let shifted = translated(doc, by: -lo)
        let svg = SVGExport.svg(for: shifted, size: hi - lo)
        guard let url = askURL(name: "DeskNotes.svg", type: .svg) else { return }
        try? svg.write(to: url, atomically: true, encoding: .utf8)
    }

    static func savePNG(_ doc: CanvasDocument) {
        guard let (lo, hi) = bounds(of: doc) else { return }
        let size = hi - lo
        let content = Canvas { ctx, _ in
            ctx.fill(Path(CGRect(x: 0, y: 0, width: size.x, height: size.y)), with: .color(.white))
            let vp = Viewport(origin: lo, scale: 1)
            for s in doc.strokes { CanvasRenderer.draw(s, in: &ctx, viewport: vp) }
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

    /// Copy of `doc` with every point moved by `delta` (built through the public stroke API).
    private static func translated(_ doc: CanvasDocument, by delta: Vec2) -> CanvasDocument {
        var out = CanvasDocument()
        for s in doc.strokes {
            guard let first = s.points.first else { continue }
            out.beginStroke(at: first.position + delta, time: first.time, color: s.color, width: s.baseWidth)
            for p in s.points.dropFirst() { out.extendStroke(to: p.position + delta, time: p.time) }
            out.endStroke()
        }
        return out
    }
}
