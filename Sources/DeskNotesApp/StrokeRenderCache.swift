import DeskNotesCore
import Foundation

/// Caches the Catmull–Rom smoothed canvas-space polyline of each committed stroke, keyed by stroke id.
///
/// A committed stroke's points never change, so smoothing runs once per stroke instead of on every redraw.
/// Entries are validated against the point count so an edited stroke is re-smoothed.
final class StrokeRenderCache {
    private struct Entry {
        let pointCount: Int
        let smoothed: [Vec2]
    }

    private var entries: [UUID: Entry] = [:]
    /// Number of smoothing passes performed (for performance verification).
    private(set) var smoothingCount = 0

    /// Smoothed canvas-space polyline for a committed stroke; computed on first use, then reused.
    func smoothed(for stroke: Stroke) -> [Vec2] {
        if let e = entries[stroke.id], e.pointCount == stroke.points.count { return e.smoothed }
        let s = smoothUncached(stroke)
        entries[stroke.id] = Entry(pointCount: stroke.points.count, smoothed: s)
        return s
    }

    /// Smooths without caching (used for the live active stroke).
    func smoothUncached(_ stroke: Stroke) -> [Vec2] {
        smoothingCount += 1
        return StrokeSmoothing.catmullRom(stroke.points.map(\.position), samplesPerSegment: 6)
    }

    /// Drops entries for strokes that no longer exist (undo / clear).
    func prune(keeping strokes: [Stroke]) {
        guard entries.count > strokes.count else { return }
        let live = Set(strokes.map(\.id))
        entries = entries.filter { live.contains($0.key) }
    }
}
