import Foundation

/// Exports a document as a standalone SVG string.
public enum SVGExport {
    /// SVG with a `size`-sized viewBox in canvas units; one `<path>` per stroke, or a `<circle>` for a single-point dot.
    public static func svg(for doc: CanvasDocument, size: Vec2) -> String {
        var out = "<svg xmlns=\"http://www.w3.org/2000/svg\" width=\"\(num(size.x))\" height=\"\(num(size.y))\" "
        out += "viewBox=\"0 0 \(num(size.x)) \(num(size.y))\">\n"
        for s in doc.strokes {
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
