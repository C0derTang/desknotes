import Foundation
import Testing

@testable import DeskNotesCore

@Suite struct CapturedInkRenderModelTests {
    private static let rasterW = 1000
    private static let rasterH = 750
    private static let placement = CapturedInkPlacement(canvasMin: .zero, canvasMax: Vec2(800, 600), color: .black)

    /// Ink count and alpha sum of the model's tiles.
    private static func signature(_ model: CapturedInkRenderModel) -> (count: Int, sum: Int) {
        var count = 0
        var sum = 0
        for tile in model.tiles.values {
            for a in tile.alpha where a > 0 {
                count += 1
                sum += Int(a)
            }
        }
        return (count, sum)
    }

    /// Ink count and alpha sum of the document's full rebuild.
    private static func signature(_ doc: CanvasDocument) -> (count: Int, sum: Int) {
        var count = 0
        var sum = 0
        for layer in doc.capturedInkLayers() {
            for a in layer.alpha where a > 0 {
                count += 1
                sum += Int(a)
            }
        }
        return (count, sum)
    }

    /// A horizontal stroke at canvas row `row` from x0 to x0 + 40, as tracked points.
    private static func draw(_ doc: inout CanvasDocument, row: Double, x0: Double) {
        doc.beginStroke(at: Vec2(x0, row), time: 0, color: .black, width: 3)
        for k in 1...10 { doc.extendStroke(to: Vec2(x0 + 4 * Double(k), row), time: Double(k)) }
        doc.endStroke()
    }

    /// The ink under that stroke (raster pixels), owned by `owner`.
    private static func ink(row: Double, x0: Double, owner: UUID?, alpha: UInt8 = 180) -> CapturedInkPatch {
        let y = Int(row / 600 * Double(rasterH))
        let xs = Int(x0 / 800 * Double(rasterW))..<Int((x0 + 40) / 800 * Double(rasterW))
        let pixels = xs.map { Int32(y * rasterW + $0) }
        return CapturedInkPatch(
            placement: placement, rasterWidth: rasterW, rasterHeight: rasterH, strokeID: owner, pixels: pixels,
            alpha: [UInt8](repeating: alpha, count: pixels.count))
    }

    private static func expectMatches(_ model: inout CapturedInkRenderModel, _ doc: CanvasDocument) {
        model.update(from: doc)
        let incremental = signature(model)
        let full = signature(doc)
        #expect(incremental.count == full.count)
        #expect(incremental.sum == full.sum)
        let remainders = doc.strokeRemaindersOverCapturedInk()
        #expect(model.remainders == remainders)
    }

    /// Incremental updates match a full rebuild through appends, undo, redo, clear and a cancelled stroke.
    @Test func matchesFullRebuild() {
        var doc = CanvasDocument()
        var model = CapturedInkRenderModel()
        Self.expectMatches(&model, doc)
        for k in 0..<6 {
            let row = 100 + 40 * Double(k)
            Self.draw(&doc, row: row, x0: 100)
            Self.expectMatches(&model, doc)
            doc.addCapturedInk(Self.ink(row: row, x0: 100, owner: doc.strokes.last?.id))
            Self.expectMatches(&model, doc)
        }
        doc.addCapturedInk(Self.ink(row: 500, x0: 300, owner: nil))
        Self.expectMatches(&model, doc)
        // Ink credited to the stroke being drawn, then the stroke is committed.
        doc.beginStroke(at: Vec2(400, 100), time: 0, color: .black, width: 3)
        doc.extendStroke(to: Vec2(440, 100), time: 1)
        let active = doc.activeStroke?.id
        doc.addCapturedInk(Self.ink(row: 100, x0: 400, owner: active))
        Self.expectMatches(&model, doc)
        doc.endStroke()
        Self.expectMatches(&model, doc)
        doc.undo()
        Self.expectMatches(&model, doc)
        doc.undo()
        Self.expectMatches(&model, doc)
        doc.redo()
        Self.expectMatches(&model, doc)
        doc.clear()
        Self.expectMatches(&model, doc)
        doc.addCapturedInk(Self.ink(row: 300, x0: 500, owner: nil))
        Self.expectMatches(&model, doc)
        doc.undo()
        Self.expectMatches(&model, doc)
        doc.beginStroke(at: Vec2(600, 400), time: 0, color: .black, width: 3)
        doc.addCapturedInk(Self.ink(row: 400, x0: 600, owner: doc.activeStroke?.id))
        Self.expectMatches(&model, doc)
        doc.cancelStroke()
        Self.expectMatches(&model, doc)
    }

    /// 600 strokes with 25k pixels of ink: an append only touches its own tiles and stroke, instead of rebuilding
    /// everything (the full rebuild is what the first version of the app cache did on every revision).
    @Test func appendIsCheaperThanFullRebuild() {
        var doc = CanvasDocument()
        var model = CapturedInkRenderModel()
        for k in 0..<600 {
            let row = 20 + Double(k / 12) * 11
            let x0 = 20 + Double(k % 12) * 60
            Self.draw(&doc, row: row, x0: x0)
            doc.addCapturedInk(Self.ink(row: row, x0: x0, owner: doc.strokes.last?.id))
        }
        model.update(from: doc)
        let clock = ContinuousClock()
        let fullStart = clock.now
        let layers = doc.capturedInkLayers()
        let remainders = doc.strokeRemaindersOverCapturedInk()
        let full = clock.now - fullStart
        #expect(!layers.isEmpty)
        #expect(remainders.count == 600)
        let before = model.pixelsWritten
        let appends = 20
        let incrementalStart = clock.now
        for k in 0..<appends {
            let last = doc.strokes[doc.strokes.count - 1 - k]
            let p = last.points[0].position
            doc.addCapturedInk(Self.ink(row: p.y + 2, x0: p.x, owner: last.id, alpha: 220))
            model.update(from: doc)
        }
        let perAppend = (clock.now - incrementalStart) / appends
        let written = model.pixelsWritten - before
        #expect(written > 0)
        #expect(written < appends * 60)
        print("captured-ink rebuild: full \(full), incremental append \(perAppend) (\(written) px written)")
        #expect(perAppend < full)
    }
}
