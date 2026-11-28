import Foundation

/// One result row: a named run with numeric metrics (JSON and table output share it).
struct RunResult: Codable {
    var name: String
    var frames: Int
    var metrics: [String: Double]
    var notes: [String: String] = [:]
}

struct Report: Codable {
    var mode: String
    var stubs: [String]
    var results: [RunResult]
}

func printJSON(_ report: Report) {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
    if let data = try? encoder.encode(report), let text = String(data: data, encoding: .utf8) { print(text) }
}

/// Prints `rows` as an aligned table with the given metric columns (missing values print "-").
func printTable(_ rows: [RunResult], columns: [(key: String, title: String, digits: Int)]) {
    var table: [[String]] = [["run", "frames"] + columns.map(\.title)]
    for r in rows {
        let cells = columns.map { c -> String in
            guard let v = r.metrics[c.key] else { return "-" }
            return String(format: "%.\(c.digits)f", v)
        }
        table.append([r.name, String(r.frames)] + cells)
    }
    let widths = table[0].indices.map { i in table.map { $0[i].count }.max() ?? 0 }
    for (n, row) in table.enumerated() {
        let line = row.indices.map { i in
            i == 0
                ? row[i].padding(toLength: widths[i], withPad: " ", startingAt: 0)
                : String(repeating: " ", count: widths[i] - row[i].count) + row[i]
        }
        print(line.joined(separator: "  "))
        if n == 0 { print(String(repeating: "-", count: line.joined(separator: "  ").count)) }
    }
}

func printStubs(_ stubs: [String]) {
    guard !stubs.isEmpty else { return }
    print("STUB stages in use (metrics for these are placeholders): " + stubs.joined(separator: ", "))
}

func timingRows(_ samples: [String: [Double]]) -> [RunResult] {
    ["roles", "tip", "contact", "ink", "gestures", "total"].compactMap { stage in
        guard let v = samples[stage], !v.isEmpty else { return nil }
        let mean = v.reduce(0, +) / Double(v.count)
        var sorted = v
        sorted.sort()
        let p95 = sorted[min(sorted.count - 1, Int(Double(sorted.count) * 0.95))]
        return RunResult(
            name: stage, frames: v.count, metrics: ["mean_ms": mean, "p95_ms": p95, "max_ms": sorted.last!])
    }
}
