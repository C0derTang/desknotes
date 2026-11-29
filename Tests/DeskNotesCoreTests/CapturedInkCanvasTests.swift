import Foundation
import Testing

@testable import DeskNotesCore

/// Drives a document and a `CapturedInkIngest` the way `AppModel.apply` does.
private struct InkHarness {
    static let viewSize = Vec2(800, 600)
    static let rasterW = 1000
    static let rasterH = 750

    var doc = CanvasDocument()
    var ingest = CapturedInkIngest()
    var viewport = Viewport()
    var nextOrdinal = 0

    var placement: CapturedInkPlacement {
        CapturedInkPlacement(viewport: viewport, viewSize: Self.viewSize, color: .black)
    }

    /// A tracked stroke along `desk` points; returns its engine ordinal.
    @discardableResult
    mutating func trackedStroke(_ desk: [Vec2]) -> Int {
        let ordinal = nextOrdinal
        nextOrdinal += 1
        for (i, p) in desk.enumerated() {
            let event: InkEvent = i == 0 ? .began(p, time: 0) : .moved(p, time: Double(i))
            doc.apply(event, viewport: viewport, viewSize: Self.viewSize, color: .black, width: 3)
            ingest.penSeen(at: p, placement: placement)
            if i == 0 {
                ingest.strokeBegan(ordinal: ordinal, id: doc.activeStroke?.id, at: p, placement: placement)
            } else {
                ingest.strokeMoved(to: p)
            }
        }
        doc.apply(.ended(time: 99), viewport: viewport, viewSize: Self.viewSize, color: .black, width: 3)
        ingest.strokeEnded()
        return ordinal
    }

    /// Captured ink along `desk` points (pixels within 1 px of the polyline), credited to `credits`.
    mutating func capture(_ desk: [Vec2], credits: [Int: Int] = [:]) -> Int {
        let update = Self.update(desk, credits: credits)
        var added = 0
        for patch in ingest.ingest(update, placement: placement) {
            added += patch.pixels.count
            doc.addCapturedInk(patch)
        }
        return added
    }

    /// Raster pixels along a desk polyline as one full-raster-width tile band.
    static func update(_ desk: [Vec2], credits: [Int: Int]) -> CapturedInkUpdate {
        var set = Set<Int>()
        for k in 0..<max(desk.count - 1, 1) {
            let a = desk[k] * Vec2(Double(rasterW), Double(rasterH))
            let b = desk[min(k + 1, desk.count - 1)] * Vec2(Double(rasterW), Double(rasterH))
            let steps = max(Int(a.distance(to: b).rounded(.up)), 1)
            for s in 0...steps {
                let p = a + (b - a) * (Double(s) / Double(steps))
                set.insert(Int(p.y) * rasterW + Int(p.x))
            }
        }
        let rows = set.map { $0 / rasterW }
        let y0 = rows.min() ?? 0
        let y1 = rows.max() ?? 0
        var alpha = [UInt8](repeating: 0, count: rasterW * (y1 - y0 + 1))
        for g in set { alpha[g - y0 * rasterW] = 200 }
        let tile = CapturedInkTile(x: 0, y: y0, width: rasterW, height: y1 - y0 + 1, alpha: alpha)
        return CapturedInkUpdate(rasterWidth: rasterW, rasterHeight: rasterH, tiles: [tile], strokeCredits: credits)
    }

    /// Number of visible captured ink pixels.
    var visibleInk: Int { doc.visibleCapturedInk.reduce(0) { $0 + $1.pixels.count } }
}

@Suite struct CapturedInkIngestTests {
    @Test func eachPixelIsAddedOnce() {
        var h = InkHarness()
        let line = [Vec2(0.2, 0.5), Vec2(0.4, 0.5)]
        let first = h.capture(line)
        #expect(first > 150)
        let again = h.capture(line)
        #expect(again == 0)
        #expect(h.visibleInk == first)
    }

    @Test func creditsAreABudgetForTheNearestStrokes() {
        var h = InkHarness()
        let a = h.trackedStroke([Vec2(0.2, 0.3), Vec2(0.3, 0.3)])
        let b = h.trackedStroke([Vec2(0.2, 0.6), Vec2(0.3, 0.6)])
        let idA = h.doc.strokes[0].id
        let idB = h.doc.strokes[1].id
        // Ink along A and along B in one update; the engine credits 50 pixels to A and 30 to B.
        var update = InkHarness.update([Vec2(0.2, 0.3), Vec2(0.3, 0.3)], credits: [a: 50, b: 30])
        update.tiles += InkHarness.update([Vec2(0.2, 0.6), Vec2(0.3, 0.6)], credits: [:]).tiles
        var owned: [UUID?: Int] = [:]
        for patch in h.ingest.ingest(update, placement: h.placement) {
            owned[patch.strokeID, default: 0] += patch.pixels.count
            h.doc.addCapturedInk(patch)
        }
        let ownedA = owned[idA] ?? 0
        let ownedB = owned[idB] ?? 0
        let page = owned[nil] ?? 0
        let total = ownedA + ownedB
        #expect(total == 80)
        #expect(page > 100)
        // Every pixel given to A lies on A's line (y = 0.3), every pixel given to B on B's.
        for patch in h.doc.capturedInk {
            for p in patch.pixels {
                let y = Double(Int(p) / InkHarness.rasterW) / Double(InkHarness.rasterH)
                if patch.strokeID == idA { #expect(abs(y - 0.3) < 0.01) }
                if patch.strokeID == idB { #expect(abs(y - 0.6) < 0.01) }
            }
        }
    }

    /// The engine credits ink to a stroke, but another (uncredited) stroke lies right under it: the ink goes to the
    /// nearer stroke, never to the farther credited one.
    @Test func inkNeverGoesToAFartherCreditedStroke() {
        var h = InkHarness()
        h.trackedStroke([Vec2(0.30, 0.40), Vec2(0.30, 0.50)])
        let next = h.trackedStroke([Vec2(0.32, 0.40), Vec2(0.32, 0.50)])
        _ = h.capture([Vec2(0.30, 0.40), Vec2(0.30, 0.50)], credits: [next: 10_000])
        let nextID = h.doc.strokes[1].id
        let firstID = h.doc.strokes[0].id
        let toNext = h.doc.capturedInk.filter { $0.strokeID == nextID }.count
        let toFirst = h.doc.capturedInk.filter { $0.strokeID == firstID }.reduce(0) { $0 + $1.pixels.count }
        #expect(toNext == 0)
        #expect(toFirst > 50)
    }

    @Test func farInkIsPageInkEvenWhenCredited() {
        var h = InkHarness()
        let a = h.trackedStroke([Vec2(0.1, 0.1), Vec2(0.15, 0.1)])
        _ = h.capture([Vec2(0.6, 0.8), Vec2(0.7, 0.8)], credits: [a: 40])
        #expect(h.doc.capturedInk.allSatisfy { $0.strokeID == nil })
    }

    @Test func resetStartsANewSessionWithoutLosingCanvasInk() {
        var h = InkHarness()
        let line = [Vec2(0.2, 0.5), Vec2(0.4, 0.5)]
        let first = h.capture(line)
        h.ingest.reset()
        // A fresh engine raster re-reports its tiles; only pixels new to this session are added again.
        let other = h.capture([Vec2(0.2, 0.7), Vec2(0.4, 0.7)])
        #expect(other > 150)
        #expect(h.visibleInk == first + other)
    }
}

@Suite struct CapturedInkAnchoringTests {
    /// Ink captured under a stroke stays on that stroke (in view space) through later pans and zooms.
    @Test func inkFollowsPanAndZoomLikeStrokes() throws {
        var h = InkHarness()
        h.viewport = Viewport(origin: Vec2(40, -20), scale: 1.5)
        let desk = [Vec2(0.25, 0.4), Vec2(0.55, 0.45)]
        let a = h.trackedStroke(desk)
        // The view moves between the stroke and its capture (capture can lag the pen): ink still goes to the stroke's
        // placement.
        h.viewport.pan(byView: Vec2(120, 35))
        _ = h.capture(desk, credits: [a: 500])
        // Later navigation.
        h.viewport.zoom(by: 2.5, anchorView: Vec2(300, 200))
        h.viewport.pan(byView: Vec2(-75, 10))
        let layer = try #require(h.doc.capturedInkLayers().first)
        let stroke = h.doc.strokes[0]
        for (k, d) in desk.enumerated() {
            // Where the layer puts desk point d, against where the stroke has it, both in today's view.
            let span = layer.canvasMax - layer.canvasMin
            let cell = Vec2(span.x / Double(layer.width), span.y / Double(layer.height))
            let full = CapturedInkPlacement(
                viewport: Viewport(origin: Vec2(40, -20), scale: 1.5), viewSize: InkHarness.viewSize, color: .black)
            let inkView = h.viewport.toView(full.canvasPoint(desk: d))
            let strokeView = h.viewport.toView(stroke.points[k].position)
            let error = inkView.distance(to: strokeView)
            #expect(error < 1e-6)
            // And the layer really holds ink at that point.
            let local = (full.canvasPoint(desk: d) - layer.canvasMin) / cell
            let x = min(max(Int(local.x), 0), layer.width - 1)
            let y = min(max(Int(local.y), 0), layer.height - 1)
            var found = false
            for yy in max(y - 2, 0)...min(y + 2, layer.height - 1) {
                for xx in max(x - 2, 0)...min(x + 2, layer.width - 1) where layer.alpha[yy * layer.width + xx] > 0 {
                    found = true
                }
            }
            #expect(found)
        }
        // The layer is stored in canvas space: navigation did not move it.
        let before = layer.canvasMin
        h.viewport.pan(byView: Vec2(500, 500))
        let after = try #require(h.doc.capturedInkLayers().first).canvasMin
        #expect(before == after)
    }

    /// Capture confirms ink late, often after the hand moved off and a pan started: page ink goes where the view showed
    /// desk space when the pen was there, not where it shows it at capture.
    @Test func pageInkConfirmedAfterAPanLandsWhereItWasWritten() throws {
        var h = InkHarness()
        let desk = [Vec2(0.5, 0.5), Vec2(0.6, 0.5)]
        let before = h.placement
        // Written while the tracker saw no pen-down (no stroke recorded), only the hovering pen.
        for p in desk { h.ingest.penSeen(at: p, placement: h.placement) }
        h.viewport.pan(byView: Vec2(-200, 40))
        h.viewport.zoom(by: 1.5, anchorView: Vec2(100, 100))
        _ = h.capture(desk)
        let patch = try #require(h.doc.capturedInk.first)
        #expect(patch.strokeID == nil)
        #expect(patch.placement == before)
        // Ink the pen never came near: the current view.
        _ = h.capture([Vec2(0.1, 0.9), Vec2(0.15, 0.9)])
        let last = try #require(h.doc.capturedInk.last)
        #expect(last.placement == h.placement)
    }
}

@Suite struct CapturedInkUndoTests {
    @Test func undoRemovesAStrokeWithItsInkAndRedoRestoresBoth() {
        var h = InkHarness()
        let line = [Vec2(0.2, 0.5), Vec2(0.4, 0.5)]
        let a = h.trackedStroke(line)
        let credited = h.capture(line, credits: [a: 10_000])
        #expect(credited > 150)
        let page = h.capture([Vec2(0.2, 0.8), Vec2(0.3, 0.8)])
        #expect(h.visibleInk == credited + page)
        h.doc.undo()
        #expect(h.doc.strokes.isEmpty)
        #expect(h.visibleInk == page)
        h.doc.redo()
        #expect(h.doc.strokes.count == 1)
        #expect(h.visibleInk == credited + page)
    }

    @Test func inkCreditedToAnUndoneStrokeComesBackWithRedo() {
        var h = InkHarness()
        let line = [Vec2(0.2, 0.5), Vec2(0.4, 0.5)]
        let a = h.trackedStroke(line)
        h.doc.undo()
        let late = h.capture(line, credits: [a: 10_000])
        #expect(late > 150)
        #expect(h.visibleInk == 0)
        h.doc.redo()
        #expect(h.visibleInk == late)
    }

    @Test func inkOfAStrokeThatCannotComeBackIsDropped() {
        var h = InkHarness()
        let line = [Vec2(0.2, 0.5), Vec2(0.4, 0.5)]
        let a = h.trackedStroke(line)
        h.doc.undo()
        h.trackedStroke([Vec2(0.6, 0.2), Vec2(0.7, 0.2)])
        _ = h.capture(line, credits: [a: 10_000])
        #expect(h.doc.capturedInk.allSatisfy { $0.strokeID != h.doc.strokes.first?.id })
        #expect(h.doc.capturedInk.allSatisfy { $0.strokeID == nil })
    }

    @Test func clearRemovesEverythingAsOneStep() {
        var h = InkHarness()
        let line = [Vec2(0.2, 0.5), Vec2(0.4, 0.5)]
        let a = h.trackedStroke(line)
        let credited = h.capture(line, credits: [a: 10_000])
        let page = h.capture([Vec2(0.2, 0.8), Vec2(0.3, 0.8)])
        h.doc.clear()
        #expect(h.doc.strokes.isEmpty)
        #expect(h.visibleInk == 0)
        #expect(h.doc.capturedInkLayers().isEmpty)
        // Page ink captured after the clear stays; undo brings the cleared content back on top of it.
        let after = h.capture([Vec2(0.6, 0.1), Vec2(0.7, 0.1)])
        h.doc.undo()
        #expect(h.doc.strokes.count == 1)
        #expect(h.visibleInk == credited + page + after)
        // Redo clears again, including the ink captured since.
        h.doc.redo()
        #expect(h.visibleInk == 0)
        h.doc.undo()
        #expect(h.visibleInk == credited + page + after)
    }

    @Test func clearWithOnlyPageInkIsUndoable() {
        var h = InkHarness()
        let page = h.capture([Vec2(0.2, 0.8), Vec2(0.3, 0.8)])
        #expect(page > 50)
        h.doc.clear()
        #expect(h.visibleInk == 0)
        #expect(h.doc.canUndo)
        h.doc.undo()
        #expect(h.visibleInk == page)
    }
}

@Suite struct CapturedInkReplacementTests {
    @Test func coveredCreditedStrokeIsReplaced() {
        var h = InkHarness()
        let line = [Vec2(0.2, 0.5), Vec2(0.4, 0.5)]
        let a = h.trackedStroke(line)
        // The real ink is a few raster pixels off the tracked stroke.
        _ = h.capture([Vec2(0.203, 0.506), Vec2(0.403, 0.506)], credits: [a: 10_000])
        let remainders = h.doc.strokeRemaindersOverCapturedInk()
        let parts = remainders[h.doc.strokes[0].id]
        #expect(parts == [])
        #expect(h.doc.strokesShownOverCapturedInk().isEmpty)
    }

    /// Only the part of a stroke whose ink was captured is replaced; the rest stays drawn.
    @Test func partlyCapturedStrokeKeepsTheRest() throws {
        var h = InkHarness()
        // A stroke of 21 points along y = 0.5 from x = 0.2 to 0.6; only the left half's ink is captured.
        let desk = (0...20).map { Vec2(0.2 + 0.02 * Double($0), 0.5) }
        let a = h.trackedStroke(desk)
        _ = h.capture([Vec2(0.2, 0.5), Vec2(0.4, 0.5)], credits: [a: 10_000])
        let parts = try #require(h.doc.strokeRemaindersOverCapturedInk()[h.doc.strokes[0].id])
        #expect(parts.count == 1)
        let kept = parts[0].points.map(\.position.x)
        // Canvas x = desk x * 800. The ink ends at 320; the remainder starts within one point (16 pt) plus the coverage
        // radius of it, and runs to the stroke's end.
        let start = kept.first ?? 0
        let end = kept.last ?? 0
        let lowest: Double = 320 - 16
        #expect(start >= lowest)
        #expect(start < 360)
        #expect(abs(end - 480) < 1e-9)
    }

    /// The engine credits the previous letter's ink to the next stroke: the next stroke's own ink was not captured,
    /// so it must stay visible.
    @Test func misCreditedStrokeStaysVisible() {
        var h = InkHarness()
        h.trackedStroke([Vec2(0.20, 0.5), Vec2(0.22, 0.45)])
        let next = h.trackedStroke([Vec2(0.24, 0.5), Vec2(0.29, 0.43)])
        _ = h.capture([Vec2(0.20, 0.5), Vec2(0.22, 0.45)], credits: [next: 10_000])
        let nextID = h.doc.strokes[1].id
        #expect(h.doc.strokeRemaindersOverCapturedInk()[nextID] == nil)
        // The ink went to the stroke it lies on, which is replaced by it; the next stroke is drawn whole.
        let shown = h.doc.strokesShownOverCapturedInk()
        #expect(shown.count == 1)
        #expect(shown.first?.id == nextID)
        #expect(shown.first?.points.count == 2)
    }

    /// Reviewer probe: an "h" leg whose ink was captured, an "i" `gap` raster pixels to its right with no ink of its
    /// own, the leg's ink credited to the "i". Every "i" point must stay drawn; the leg is replaced.
    @Test(arguments: [6, 8, 10, 12, 16, 20])
    func neighborsInkNeverHidesAStroke(gap: Int) {
        var h = InkHarness()
        let w = Double(InkHarness.rasterW)
        let legX = 0.4
        let iX = legX + Double(gap) / w
        let leg = (0...10).map { Vec2(legX, 0.40 + 0.01 * Double($0)) }
        let dot = (0...10).map { Vec2(iX, 0.42 + 0.008 * Double($0)) }
        h.trackedStroke(leg)
        let i = h.trackedStroke(dot)
        _ = h.capture([leg[0], leg[10]], credits: [i: 10_000])
        let iID = h.doc.strokes[1].id
        let legID = h.doc.strokes[0].id
        let remainders = h.doc.strokeRemaindersOverCapturedInk()
        #expect(remainders[iID] == nil)
        let shown = h.doc.strokesShownOverCapturedInk().filter { $0.id == iID }
        let kept = shown.reduce(0) { $0 + $1.points.count }
        #expect(kept == 11)
        #expect(remainders[legID] == [])
    }

    @Test func uncreditedStrokesStay() {
        var h = InkHarness()
        let line = [Vec2(0.2, 0.5), Vec2(0.4, 0.5)]
        h.trackedStroke(line)
        // Mouse stroke over the same place.
        h.doc.beginStroke(at: Vec2(160, 300), time: 0, color: .red, width: 2)
        h.doc.extendStroke(to: Vec2(320, 300), time: 1)
        h.doc.endStroke()
        _ = h.capture(line)
        #expect(h.doc.strokeRemaindersOverCapturedInk().isEmpty)
        #expect(h.doc.strokesShownOverCapturedInk() == h.doc.strokes)
    }
}

@Suite struct CapturedInkExportTests {
    @Test func svgHasInkAndLeavesOutReplacedStrokes() throws {
        var h = InkHarness()
        let line = [Vec2(0.2, 0.5), Vec2(0.4, 0.5)]
        let a = h.trackedStroke(line)
        h.trackedStroke([Vec2(0.6, 0.2), Vec2(0.7, 0.3)])
        _ = h.capture(line, credits: [a: 10_000])
        let (layers, shown) = h.doc.exportContent()
        #expect(layers.count == 1)
        #expect(shown.count == 1)
        #expect(shown.first?.id == h.doc.strokes[1].id)
        let bounds = try #require(h.doc.exportBounds())
        let layer = layers[0]
        #expect(bounds.min.x <= layer.canvasMin.x)
        #expect(bounds.max.x >= layer.canvasMax.x)
        let svg = SVGExport.svg(canvasOf: h.doc, origin: bounds.min, size: bounds.max - bounds.min)
        // One ink path (one opacity level), plus the one stroke that was not replaced.
        let paths = svg.components(separatedBy: "<path").count - 1
        #expect(paths == 2)
        #expect(svg.contains("stroke-linecap"))
        #expect(svg.contains("fill=\"rgba(0,0,0,"))
        // The ink path starts at the layer's top-left inked pixel, relative to the export origin: the line's first
        // pixel is the crop's corner.
        let corner = layer.canvasMin - bounds.min
        let start = "M\(Self.svgNumber(corner.x)) \(Self.svgNumber(corner.y))h"
        #expect(svg.contains(start))
        let cell = layer.pixelSize
        let runWidth = Self.svgNumber(Double(layer.width) * cell.x)
        #expect(svg.contains("h\(runWidth)v"))
    }

    /// `SVGExport`'s number format (3 decimals, integers without a fraction).
    private static func svgNumber(_ v: Double) -> String {
        let r = (v * 1000).rounded() / 1000
        if r == r.rounded() { return String(Int(r)) }
        return String(r)
    }
}
