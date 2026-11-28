import AppKit
import DeskNotesCore
import SwiftUI

/// Draws the dot grid and all strokes for `viewport` into a graphics context.
enum CanvasRenderer {
    static func color(_ c: RGBAColor) -> Color { Color(.sRGB, red: c.r, green: c.g, blue: c.b, opacity: c.a) }

    static func drawGrid(_ ctx: inout GraphicsContext, size: CGSize, viewport: Viewport, dot: Color) {
        var spacing = 32.0
        while spacing * viewport.scale < 14 { spacing *= 2 }
        let step = spacing * viewport.scale
        let topLeft = viewport.toCanvas(.zero)
        let startX = (topLeft.x / spacing).rounded(.down) * spacing
        let startY = (topLeft.y / spacing).rounded(.down) * spacing
        let r = max(0.9, min(1.6, step * 0.05))
        var path = Path()
        var cy = startY
        while viewport.toView(Vec2(0, cy)).y < Double(size.height) + step {
            var cx = startX
            while viewport.toView(Vec2(cx, 0)).x < Double(size.width) + step {
                let v = viewport.toView(Vec2(cx, cy))
                path.addEllipse(in: CGRect(x: v.x - r, y: v.y - r, width: 2 * r, height: 2 * r))
                cx += spacing
            }
            cy += spacing
        }
        ctx.fill(path, with: .color(dot))
    }

    static func draw(_ stroke: Stroke, in ctx: inout GraphicsContext, viewport: Viewport) {
        guard let first = stroke.points.first else { return }
        let color = color(stroke.color)
        if stroke.points.count == 1 {
            let v = viewport.toView(first.position)
            let r = max(first.width * viewport.scale / 2, 0.5)
            ctx.fill(Path(ellipseIn: CGRect(x: v.x - r, y: v.y - r, width: 2 * r, height: 2 * r)), with: .color(color))
            return
        }
        let smooth = StrokeSmoothing.catmullRom(stroke.points.map(\.position), samplesPerSegment: 6)
        let pts = smooth.map { viewport.toView($0) }
        let widths = stroke.points.map(\.width)
        let style = { (w: Double) in
            StrokeStyle(lineWidth: max(w * viewport.scale, 0.5), lineCap: .round, lineJoin: .round)
        }
        if widths.allSatisfy({ $0 == widths[0] }) {
            var path = Path()
            path.move(to: CGPoint(x: pts[0].x, y: pts[0].y))
            for p in pts.dropFirst() { path.addLine(to: CGPoint(x: p.x, y: p.y)) }
            ctx.stroke(path, with: .color(color), style: style(widths[0]))
        } else {
            let perSeg = Double(pts.count - 1) / Double(widths.count - 1)
            for i in 1..<pts.count {
                let w = widths[min(Int((Double(i) / perSeg).rounded()), widths.count - 1)]
                var path = Path()
                path.move(to: CGPoint(x: pts[i - 1].x, y: pts[i - 1].y))
                path.addLine(to: CGPoint(x: pts[i].x, y: pts[i].y))
                ctx.stroke(path, with: .color(color), style: style(w))
            }
        }
    }
}

/// The drawing surface: dot grid, strokes, hover cursor, and mouse/trackpad input.
struct CanvasView: View {
    @EnvironmentObject var model: AppModel
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        GeometryReader { geo in
            ZStack {
                Color(nsColor: .textBackgroundColor)
                Canvas { ctx, size in
                    CanvasRenderer.drawGrid(
                        &ctx, size: size, viewport: model.viewport,
                        dot: scheme == .dark ? .white.opacity(0.14) : .black.opacity(0.14))
                    for s in model.document.strokes { CanvasRenderer.draw(s, in: &ctx, viewport: model.viewport) }
                    if let s = model.document.activeStroke {
                        CanvasRenderer.draw(s, in: &ctx, viewport: model.viewport)
                    }
                    if let h = model.hoverPoint {
                        let r = max(model.penWidth * model.viewport.scale / 2, 2) + 1
                        let rect = CGRect(x: h.x - r, y: h.y - r, width: 2 * r, height: 2 * r)
                        ctx.stroke(
                            Path(ellipseIn: rect), with: .color(CanvasRenderer.color(model.penColor).opacity(0.7)),
                            lineWidth: 1)
                    }
                }
                InputCaptureView(model: model)
                if model.document.strokes.isEmpty && model.document.activeStroke == nil {
                    VStack(spacing: 6) {
                        Image(systemName: "pencil.tip").font(.system(size: 28, weight: .light))
                        Text("Draw with the mouse, or place a pen on the desk")
                            .font(.callout)
                    }
                    .foregroundStyle(.tertiary)
                    .allowsHitTesting(false)
                }
            }
            .clipped()
            .onAppear { model.viewSize = geo.size }
            .onChange(of: geo.size) { _, s in model.viewSize = s }
        }
    }
}

/// AppKit view that turns mouse, scroll and magnify events into model actions.
struct InputCaptureView: NSViewRepresentable {
    let model: AppModel

    func makeNSView(context: Context) -> InputNSView {
        let v = InputNSView()
        v.model = model
        return v
    }

    func updateNSView(_ nsView: InputNSView, context: Context) { nsView.model = model }

    final class InputNSView: NSView {
        weak var model: AppModel?
        override var isFlipped: Bool { true }
        override var acceptsFirstResponder: Bool { true }
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

        override func updateTrackingAreas() {
            super.updateTrackingAreas()
            for a in trackingAreas { removeTrackingArea(a) }
            addTrackingArea(
                NSTrackingArea(
                    rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
                    owner: self))
        }

        private func point(_ e: NSEvent) -> Vec2 {
            let p = convert(e.locationInWindow, from: nil)
            return Vec2(p.x, p.y)
        }

        override func mouseDown(with e: NSEvent) {
            let p = point(e)
            MainActor.assumeIsolated { model?.mouseDown(at: p, time: e.timestamp) }
        }
        override func mouseDragged(with e: NSEvent) {
            let p = point(e)
            MainActor.assumeIsolated {
                model?.mouseDragged(to: p, time: e.timestamp)
                model?.hoverPoint = CGPoint(x: p.x, y: p.y)
            }
        }
        override func mouseUp(with e: NSEvent) { MainActor.assumeIsolated { model?.mouseUp() } }
        override func mouseMoved(with e: NSEvent) {
            let p = point(e)
            MainActor.assumeIsolated { model?.hoverPoint = CGPoint(x: p.x, y: p.y) }
        }
        override func mouseExited(with e: NSEvent) { MainActor.assumeIsolated { model?.hoverPoint = nil } }

        override func scrollWheel(with e: NSEvent) {
            let k = e.hasPreciseScrollingDeltas ? 1.0 : 8.0
            let d = Vec2(e.scrollingDeltaX * k, e.scrollingDeltaY * k)
            MainActor.assumeIsolated { model?.viewport.pan(byView: d) }
        }

        override func magnify(with e: NSEvent) {
            let p = point(e)
            MainActor.assumeIsolated { model?.viewport.zoom(by: 1 + e.magnification, anchorView: p) }
        }
    }
}
