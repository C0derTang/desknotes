import DeskNotesCore
import DeskNotesTestSupport
import Foundation
import Testing

@testable import desknotes_replay

@Suite struct CanvasExportTests {
    private func replayWriting() -> CanvasReplay {
        let run = makeScenario("writing", seed: 1)
        var engine = makeEngine(makeStages(ReplayOptions()))
        var canvas = CanvasReplay()
        for f in run.frames {
            let scene = SceneRenderer.render(f.spec)
            canvas.add(engine.process(FrameInput(timestamp: f.timestamp, image: scene.image, hands: scene.hands)))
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
        let canvas = replayWriting()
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
        let canvas = replayWriting()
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
}
