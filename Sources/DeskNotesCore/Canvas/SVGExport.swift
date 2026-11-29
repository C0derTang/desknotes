import Foundation

/// Exports a document as a standalone SVG string.
public enum SVGExport {
    /// SVG with a `size`-sized viewBox in canvas units; one `<path>` per stroke, or a `<circle>` for a single-point dot.
    public static func svg(for doc: CanvasDocument, size: Vec2) -> String {
        svg(for: doc, size: size, ink: nil)
    }

    /// SVG of `doc` with the captured-ink layer underneath (one `<path>` of pixel runs per opacity level, so it stays
    /// a vector file); strokes whose index into `doc.strokes` is in `hiding` are left out (replaced by captured ink).
    public static func svg(
        for doc: CanvasDocument, size: Vec2, ink: CapturedInkLayer?, hiding: Set<Int> = []
    ) -> String {
        svg(for: doc, size: size, inkLayers: ink.map { [$0] } ?? [], hiding: hiding)
    }

    /// SVG of `doc` with the captured-ink layers underneath (in order); strokes whose index into `doc.strokes` is in
    /// `hiding` are left out.
    public static func svg(
        for doc: CanvasDocument, size: Vec2, inkLayers: [CapturedInkLayer], hiding: Set<Int> = []
    ) -> String {
        var out = "<svg xmlns=\"http://www.w3.org/2000/svg\" width=\"\(num(size.x))\" height=\"\(num(size.y))\" "
        out += "viewBox=\"0 0 \(num(size.x)) \(num(size.y))\">\n"
        for ink in inkLayers { out += inkPaths(ink) }
        for (index, s) in doc.strokes.enumerated() where !hiding.contains(index) {
            guard let first = s.points.first else { continue }
            let c = rgba(s.color)
            if s.points.count == 1 {
                out += "<circle cx=\"\(num(first.position.x))\" cy=\"\(num(first.position.y))\" "
                out += "r=\"\(num(first.width / 2))\" fill=\"\(c)\"/>\n"
            } else {
                var d = ""
                for (i, p) in s.points.enumerated() {
                    d += "\(i == 0 ? "M" : "L")\(num(p.position.x)) \(num(p.position.y))"
                    if i < s.points.count - 1 { d += " " }
                }
                out += "<path d=\"\(d)\" fill=\"none\" stroke=\"\(c)\" stroke-width=\"\(num(s.baseWidth))\" "
                out += "stroke-linecap=\"round\" stroke-linejoin=\"round\"/>\n"
            }
        }
        out += "</svg>\n"
        return out
    }

    /// Opacity levels the captured-ink raster is quantized to in SVG.
    static let inkLevels = 4

    /// One path per opacity level: each horizontal run of raster pixels at that level is a rectangle subpath.
    static func inkPaths(_ ink: CapturedInkLayer) -> String {
        guard ink.width > 0, ink.height > 0 else { return "" }
        let levels = inkLevels
        var paths = [String](repeating: "", count: levels)
        let cell = ink.pixelSize
        for y in 0..<ink.height {
            var x = 0
            while x < ink.width {
                let level = quantize(ink.alpha[y * ink.width + x], levels: levels)
                guard level > 0 else {
                    x += 1
                    continue
                }
                var end = x + 1
                while end < ink.width, quantize(ink.alpha[y * ink.width + end], levels: levels) == level { end += 1 }
                let p = ink.canvasPoint(x: x, y: y)
                let runWidth = Double(end - x) * cell.x
                paths[level - 1] += "M\(num(p.x)) \(num(p.y))h\(num(runWidth))v\(num(cell.y))h\(num(-runWidth))z"
                x = end
            }
        }
        var out = ""
        for (k, d) in paths.enumerated() where !d.isEmpty {
            var c = ink.color
            let opacity: Double = Double(k + 1) / Double(levels)
            c.a *= opacity
            out += "<path d=\"\(d)\" fill=\"\(rgba(c))\"/>\n"
        }
        return out
    }

    /// Opacity level 0...levels of an 8-bit alpha (0 only for no ink).
    private static func quantize(_ a: UInt8, levels: Int) -> Int {
        guard a > 0 else { return 0 }
        let scaled: Int = (Int(a) * levels + 254) / 255
        return min(max(scaled, 1), levels)
    }

    private static func rgba(_ c: RGBAColor) -> String {
        func b(_ v: Double) -> Int { Int((Swift.min(Swift.max(v, 0), 1) * 255).rounded()) }
        return "rgba(\(b(c.r)),\(b(c.g)),\(b(c.b)),\(num(c.a)))"
    }

    private static func num(_ v: Double) -> String {
        let r = (v * 1000).rounded() / 1000
        guard r.isFinite && abs(r) < 1e15 else { return "0" }
        if r == r.rounded() { return String(Int(r)) }
        return String(r)
    }
}
