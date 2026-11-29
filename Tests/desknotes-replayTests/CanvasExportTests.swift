import DeskNotesCore
import DeskNotesTestSupport
import Foundation
import Testing

@testable import desknotes_replay

@Suite struct CanvasExportTests {
    /// The synthetic writing replay, run once for the suite (both export tests read it).
    private static let writing = replayWriting()

    private static func replayWriting() -> CanvasReplay {
        let run = makeScenario("writing", seed: 1)
        var engine = makeEngine(makeStages(ReplayOptions()))
        var canvas = CanvasReplay()
        for f in run.frames {
            let scene = SceneRenderer.render(f.spec)
            canvas.add(engine.process(scene.frame(at: f.timestamp)))
        }
        canvas.finish()
        return canvas
    }

    @Test func parsesExportFlags() throws {
        let o = try ReplayOptions.parse(
            ["recording", "/tmp/rec", "--export-canvas", "out.png", "--export-canvas-every", "5", "/tmp/snaps"])
        #expect(o.exportCanvas == "out.png")
        #expect(o.exportCanvasEvery == 5)
        #expect(o.exportCanvasDir == "/tmp/snaps")
        #expect(throws: UsageError.self) {
            try ReplayOptions.parse(["recording", "d", "--export-canvas-every", "0", "x"])
        }
    }

    @Test func syntheticWritingExportsExpectedStrokesInsidePage() throws {
        let canvas = Self.writing
        let strokes = canvas.document.strokes
        let expected = 3
        #expect(strokes.count == expected)
        let size = CanvasReplay.canvasSize
        for stroke in strokes {
            for p in stroke.points {
                #expect(p.position.x >= 0 && p.position.x <= size.x)
                #expect(p.position.y >= 0 && p.position.y <= size.y)
            }
        }
        let svg = SVGExport.svg(for: canvas.document, size: size)
        let paths = svg.components(separatedBy: "<path ").count - 1
        let circles = svg.components(separatedBy: "<circle ").count - 1
        #expect(paths + circles == expected)
    }

    @Test func writesPNGAndSVGFiles() throws {
        let canvas = Self.writing
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("export-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let png = dir.appendingPathComponent("a.png")
        let svg = dir.appendingPathComponent("a.svg")
        try CanvasReplay.write(canvas.document, to: png.path)
        try CanvasReplay.write(canvas.document, to: svg.path)
        let pngBytes = try Data(contentsOf: png)
        let signature: [UInt8] = [0x89, 0x50, 0x4E, 0x47]
        #expect(Array(pngBytes.prefix(4)) == signature)
        let text = try String(contentsOf: svg, encoding: .utf8)
        #expect(text.hasPrefix("<svg"))
    }

    @Test func navigationMovesViewportNotExistingStrokes() {
        var canvas = CanvasReplay()
        var out = TrackingOutput()
        out.navigation = [.pan(delta: Vec2(0.1, 0))]
        canvas.add(out)
        #expect(canvas.viewport.origin.x < 0)
    }

    @Test func parsesInkCaptureFlag() throws {
        let o = try ReplayOptions.parse(["recording", "/tmp/rec", "--ink-capture", "--export-canvas", "out.png"])
        #expect(o.inkCapture)
        #expect(!ReplayOptions().inkCapture)
    }

    /// Captured ink replaces the tracked strokes it is credited to; the others stay as light previews.
    @Test func capturedInkReplacesCreditedStrokes() throws {
        var canvas = CanvasReplay()
        var first = TrackingOutput()
        first.ink = [.began(Vec2(0.1, 0.1), time: 0), .moved(Vec2(0.2, 0.1), time: 0.03), .ended(time: 0.06)]
        canvas.add(first)
        var second = TrackingOutput()
        second.ink = [.began(Vec2(0.5, 0.5), time: 0.1), .moved(Vec2(0.6, 0.5), time: 0.13), .ended(time: 0.16)]
        var alpha = [UInt8](repeating: 0, count: 16 * 16)
        for x in 2..<12 { alpha[4 * 16 + x] = 255 }
        let tile = CapturedInkTile(x: 0, y: 0, width: 16, height: 16, alpha: alpha)
        second.capturedInk = CapturedInkUpdate(
            rasterWidth: 64, rasterHeight: 48, tiles: [tile], strokeCredits: [0: 10])
        canvas.add(second)
        canvas.finish()
        #expect(canvas.superseded == [0])
        #expect(canvas.ink?.inkPixelCount == 10)
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ink-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let svgURL = dir.appendingPathComponent("a.svg")
        let pngURL = dir.appendingPathComponent("a.png")
        try canvas.write(to: svgURL.path)
        try canvas.write(to: pngURL.path)
        let svg = try String(contentsOf: svgURL, encoding: .utf8)
        // One ink path (one opacity level) plus the one remaining preview stroke.
        let paths = svg.components(separatedBy: "<path ").count - 1
        #expect(paths == 2)
        let pngBytes = try Data(contentsOf: pngURL)
        let signature: [UInt8] = [0x89, 0x50, 0x4E, 0x47]
        #expect(Array(pngBytes.prefix(4)) == signature)
    }
}
