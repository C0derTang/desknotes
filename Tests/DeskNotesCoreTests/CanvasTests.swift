import Foundation
import Testing

@testable import DeskNotesCore

@Suite struct ViewportTests {
    @Test func roundTrip() {
        let v = Viewport(origin: Vec2(13.5, -7), scale: 2.5)
        let p = Vec2(101.25, 42.5)
        let q = v.toCanvas(v.toView(p))
        #expect(abs(q.x - p.x) < 1e-9 && abs(q.y - p.y) < 1e-9)
    }

    @Test func panDirectionContentFollowsFinger() {
        var v = Viewport(origin: .zero, scale: 2)
        let before = v.toView(Vec2(10, 10))
        v.pan(byView: Vec2(30, 20))
        let after = v.toView(Vec2(10, 10))
        #expect(abs(after.x - before.x - 30) < 1e-9)
        #expect(abs(after.y - before.y - 20) < 1e-9)
    }

    @Test func zoomKeepsAnchorFixed() {
        var v = Viewport(origin: Vec2(5, 5), scale: 1.5)
        let anchor = Vec2(200, 120)
        let canvas = v.toCanvas(anchor)
        for f in [1.3, 0.7, 2.0] {
            v.zoom(by: f, anchorView: anchor)
            let back = v.toCanvas(anchor)
            #expect(abs(back.x - canvas.x) < 1e-9 && abs(back.y - canvas.y) < 1e-9)
        }
    }

    @Test func zoomClampsAndKeepsAnchor() {
        var v = Viewport(origin: Vec2(5, 5), scale: 10)
        let anchor = Vec2(50, 80)
        let canvas = v.toCanvas(anchor)
        v.zoom(by: 100, anchorView: anchor)
        #expect(v.scale == v.maxScale)
        var back = v.toCanvas(anchor)
        #expect(abs(back.x - canvas.x) < 1e-9 && abs(back.y - canvas.y) < 1e-9)
        v.zoom(by: 1e-9, anchorView: anchor)
        #expect(v.scale == v.minScale)
        back = v.toCanvas(anchor)
        #expect(abs(back.x - canvas.x) < 1e-9 && abs(back.y - canvas.y) < 1e-9)
    }

    @Test func fitCentersRect() {
        var v = Viewport()
        v.fit(min: Vec2(0, 0), max: Vec2(100, 50), viewSize: Vec2(220, 120), padding: 10)
        #expect(abs(v.scale - 2) < 1e-9)
        let c = v.toView(Vec2(50, 25))
        #expect(abs(c.x - 110) < 1e-9 && abs(c.y - 60) < 1e-9)
        let lo = v.toView(Vec2(0, 0))
        let minLo: Double = 10 - 1e-9
        #expect(lo.x >= minLo && lo.y >= minLo)
    }
}

@Suite struct CanvasDocumentTests {
    private func draw(_ doc: inout CanvasDocument, _ n: Int, color: RGBAColor = .black) {
        doc.beginStroke(at: Vec2(Double(n), 0), time: 0, color: color, width: 2)
        doc.extendStroke(to: Vec2(Double(n), 10), time: 1)
        doc.endStroke()
    }

    @Test func strokeLifecycle() {
        var doc = CanvasDocument()
        doc.extendStroke(to: Vec2(1, 1), time: 0)
        #expect(doc.activeStroke == nil)
        doc.beginStroke(at: Vec2(0, 0), time: 0, color: .red, width: 3)
        doc.extendStroke(to: Vec2(4, 5), time: 0.1)
        #expect(doc.activeStroke?.points.count == 2)
        #expect(doc.strokes.isEmpty)
        doc.endStroke()
        #expect(doc.strokes.count == 1 && doc.activeStroke == nil)
        #expect(doc.strokes[0].bounds == Stroke.Bounds(min: Vec2(0, 0), max: Vec2(4, 5)))
        doc.beginStroke(at: Vec2(1, 1), time: 0, color: .red, width: 3)
        doc.cancelStroke()
        #expect(doc.strokes.count == 1 && doc.activeStroke == nil)
    }

    @Test func dotAndBeginWhileActive() {
        var doc = CanvasDocument()
        doc.beginStroke(at: Vec2(1, 1), time: 0, color: .blue, width: 2)
        doc.beginStroke(at: Vec2(2, 2), time: 1, color: .blue, width: 2)
        #expect(doc.strokes.count == 1 && doc.strokes[0].points.count == 1)
        doc.endStroke()
        #expect(doc.strokes.count == 2)
    }

    @Test func undoRedo() {
        var doc = CanvasDocument()
        #expect(!doc.canUndo && !doc.canRedo)
        draw(&doc, 1)
        draw(&doc, 2)
        doc.undo()
        #expect(doc.strokes.count == 1 && doc.canRedo && doc.canUndo)
        doc.redo()
        #expect(doc.strokes.count == 2 && !doc.canRedo)
        doc.undo()
        draw(&doc, 3)
        #expect(!doc.canRedo)
        #expect(doc.strokes.count == 2)
    }

    @Test func clearIsSingleUndoStep() {
        var doc = CanvasDocument()
        draw(&doc, 1)
        draw(&doc, 2)
        draw(&doc, 3)
        let before = doc.strokes
        doc.clear()
        #expect(doc.strokes.isEmpty)
        doc.undo()
        #expect(doc.strokes == before)
        doc.redo()
        #expect(doc.strokes.isEmpty)
        doc.undo()
        #expect(doc.strokes == before)
        doc.undo()
        #expect(doc.strokes.count == 2)
    }

    @Test func jsonRoundTrip() throws {
        var doc = CanvasDocument()
        draw(&doc, 1, color: .green)
        draw(&doc, 2)
        doc.undo()
        doc.beginStroke(at: Vec2(9, 9), time: 5, color: .red, width: 1)
        let decoded = try CanvasDocument.decoded(from: doc.encoded())
        #expect(decoded == doc)
    }
}

@Suite struct SVGExportTests {
    @Test func svgOutput() {
        var doc = CanvasDocument()
        doc.beginStroke(at: Vec2(0, 0), time: 0, color: .red, width: 2)
        doc.extendStroke(to: Vec2(10, 5.5), time: 1)
        doc.endStroke()
        doc.beginStroke(at: Vec2(3, 3), time: 2, color: .black, width: 4)
        doc.endStroke()
        let svg = SVGExport.svg(for: doc, size: Vec2(800, 600))
        #expect(svg.contains("<svg"))
        #expect(svg.contains("viewBox=\"0 0 800 600\""))
        #expect(svg.components(separatedBy: "<path").count - 1 == 1)
        #expect(svg.components(separatedBy: "<circle").count - 1 == 1)
        #expect(svg.contains("rgba(230,26,26,1)"))
        #expect(svg.contains("M0 0 L10 5.5"))
        #expect(svg.contains("</svg>"))
    }
}

@Suite struct CanvasHardeningTests {
    @Test func zoomIgnoresNonFiniteOrNonPositiveFactor() {
        var v = Viewport(origin: Vec2(5, 5), scale: 2)
        let before = v
        for f in [Double.nan, Double.infinity, -Double.infinity, 0, -1] {
            v.zoom(by: f, anchorView: Vec2(40, 40))
            #expect(v == before)
        }
        #expect(v.scale.isFinite && v.scale == 2)
    }

    @Test func panIgnoresNonFiniteDelta() {
        var v = Viewport(origin: Vec2(5, 5), scale: 2)
        let before = v
        v.pan(byView: Vec2(Double.nan, 10))
        v.pan(byView: Vec2(10, Double.infinity))
        #expect(v == before)
        v.pan(byView: Vec2(10, 10))
        #expect(v != before)
    }

    @Test func beginStrokeIgnoresNonFinitePoint() {
        var doc = CanvasDocument()
        doc.beginStroke(at: Vec2(Double.nan, 1), time: 0, color: .black, width: 2)
        #expect(doc.activeStroke == nil)
        doc.beginStroke(at: Vec2(1, -Double.infinity), time: 0, color: .black, width: 2)
        #expect(doc.activeStroke == nil)
        doc.beginStroke(at: Vec2(1, 1), time: 0, color: .black, width: 2)
        doc.endStroke()
        #expect(doc.strokes.count == 1)
    }

    @Test func extendStrokeIgnoresNonFinitePoint() {
        var doc = CanvasDocument()
        doc.beginStroke(at: Vec2(0, 0), time: 0, color: .black, width: 2)
        doc.extendStroke(to: Vec2(Double.infinity, 3), time: 1)
        doc.extendStroke(to: Vec2(3, Double.nan), time: 2)
        #expect(doc.activeStroke?.points.count == 1)
        doc.extendStroke(to: Vec2(4, 4), time: 3)
        #expect(doc.activeStroke?.points.count == 2)
    }

    @Test func clearDropsRedoStack() {
        var doc = CanvasDocument()
        doc.beginStroke(at: Vec2(1, 0), time: 0, color: .black, width: 2)
        doc.endStroke()
        doc.beginStroke(at: Vec2(2, 0), time: 0, color: .black, width: 2)
        doc.endStroke()
        doc.undo()
        #expect(doc.canRedo)
        doc.clear()
        #expect(!doc.canRedo)
        #expect(doc.strokes.isEmpty)
    }

    @Test func svgNumbersNeverTrap() {
        var doc = CanvasDocument()
        // Finite but far beyond the safe integer range: must not trap and must not print a huge integer.
        doc.beginStroke(at: Vec2(1e20, 1), time: 0, color: .black, width: 2)
        doc.endStroke()
        // NaN width on a dot: radius must be emitted as 0, not trap.
        doc.beginStroke(at: Vec2(3, 4), time: 0, color: .black, width: Double.nan)
        doc.endStroke()
        let svg = SVGExport.svg(for: doc, size: Vec2(Double.infinity, 600))
        #expect(svg.contains("width=\"0\""))
        #expect(svg.contains("viewBox=\"0 0 0 600\""))
        #expect(svg.contains("<circle cx=\"0\" cy=\"1\" r=\"1\""))
        #expect(svg.contains("<circle cx=\"3\" cy=\"4\" r=\"0\""))
    }
}
