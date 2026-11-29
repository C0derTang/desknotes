import Foundation

/// The drawing: committed strokes, at most one in-progress stroke, captured ink, and undo/redo history.
///
/// Captured ink (`capturedInk`) is owned either by the tracked stroke it was credited to — it is shown, undone and
/// redone together with that stroke, so one undo step removes a stroke and its ink — or by the page (`strokeID` nil),
/// which only `clear()` removes (as part of the same undoable step).
public struct CanvasDocument: Sendable, Codable, Equatable {
    private enum Change: Sendable, Codable, Equatable {
        case added(Stroke)
        case cleared([Stroke], pageInk: [CapturedInkPatch])
    }

    public private(set) var strokes: [Stroke]
    public private(set) var activeStroke: Stroke?
    /// Every captured-ink patch still reachable through the history (see `visibleCapturedInk` for what is shown).
    public private(set) var capturedInk: [CapturedInkPatch]
    /// Changes whenever the committed strokes or the visible captured ink change (render caches key on it).
    public private(set) var revision: Int
    /// Changes whenever captured ink is removed, hidden or shown again, or strokes are removed (undo, redo, clear,
    /// cancel). While it stays the same, strokes and captured ink only grow: new strokes are appended, and new ink is
    /// appended to `capturedInk` or to the pixels of one of its patches, so caches can update incrementally.
    public private(set) var capturedInkEpoch: Int
    private var undoStack: [Change]
    private var redoStack: [Change]

    /// Creates an empty document.
    public init() {
        strokes = []
        activeStroke = nil
        capturedInk = []
        revision = 0
        capturedInkEpoch = 0
        undoStack = []
        redoStack = []
    }

    /// Starts a stroke; any stroke already in progress is committed first.
    public mutating func beginStroke(at p: Vec2, time: TimeInterval, color: RGBAColor, width: Double) {
        guard p.x.isFinite && p.y.isFinite else { return }
        if activeStroke != nil { endStroke() }
        activeStroke = Stroke(
            color: color, baseWidth: width, points: [StrokePoint(position: p, time: time, width: width)])
    }

    /// Appends a point (at the stroke's base width) to the active stroke; no-op when none is active.
    public mutating func extendStroke(to p: Vec2, time: TimeInterval) {
        guard p.x.isFinite && p.y.isFinite else { return }
        guard activeStroke != nil else { return }
        let w = activeStroke!.baseWidth
        activeStroke!.points.append(StrokePoint(position: p, time: time, width: w))
    }

    /// Commits the active stroke (a single-point stroke is kept as a dot) and clears the redo stack.
    public mutating func endStroke() {
        guard let s = activeStroke else { return }
        activeStroke = nil
        strokes.append(s)
        undoStack.append(.added(s))
        dropRedo()
        revision += 1
    }

    /// Discards the active stroke (and any ink credited to it) without committing it.
    public mutating func cancelStroke() {
        guard activeStroke != nil else { return }
        activeStroke = nil
        pruneUnreachableInk()
        revision += 1
        capturedInkEpoch += 1
    }

    public var canUndo: Bool { !undoStack.isEmpty }
    public var canRedo: Bool { !redoStack.isEmpty }

    /// Reverts the most recent committed change (a stroke with its captured ink, or a whole `clear()`).
    public mutating func undo() {
        guard let change = undoStack.popLast() else { return }
        switch change {
        case .added: strokes.removeLast()
        case .cleared(let old, let pageInk):
            strokes = old
            capturedInk += pageInk
        }
        redoStack.append(change)
        revision += 1
        capturedInkEpoch += 1
    }

    /// Re-applies the most recently undone change.
    public mutating func redo() {
        guard let change = redoStack.popLast() else { return }
        switch change {
        case .added(let s):
            strokes.append(s)
            undoStack.append(change)
        case .cleared:
            // Page ink captured since the undo is cleared again too, so record what is removed now.
            undoStack.append(.cleared(strokes, pageInk: takePageInk()))
            strokes = []
        }
        revision += 1
        capturedInkEpoch += 1
    }

    /// Removes all strokes, captured ink (and any active stroke) as one undoable step; no-op if there is nothing.
    public mutating func clear() {
        if activeStroke != nil {
            activeStroke = nil
            pruneUnreachableInk()
            revision += 1
            capturedInkEpoch += 1
        }
        guard !strokes.isEmpty || capturedInk.contains(where: { $0.strokeID == nil }) else { return }
        undoStack.append(.cleared(strokes, pageInk: takePageInk()))
        strokes = []
        dropRedo()
        revision += 1
        capturedInkEpoch += 1
    }

    // MARK: Captured ink

    /// Adds captured ink. Ink credited to a stroke that can no longer come back (discarded, or undone and then
    /// replaced) is dropped; ink sharing a placement and owner with an existing patch is merged into it.
    public mutating func addCapturedInk(_ patch: CapturedInkPatch) {
        guard !patch.pixels.isEmpty, patch.pixels.count == patch.alpha.count else { return }
        if let owner = patch.strokeID, owner != activeStroke?.id, !strokes.contains(where: { $0.id == owner }),
            !reachableStrokeIDs().contains(owner)
        {
            return
        }
        if let k = capturedInk.lastIndex(where: { $0.canMerge(with: patch) }) {
            capturedInk[k].pixels += patch.pixels
            capturedInk[k].alpha += patch.alpha
        } else {
            capturedInk.append(patch)
        }
        revision += 1
    }

    /// Captured ink currently shown: page ink, and ink credited to a stroke on the canvas (committed or active).
    public var visibleCapturedInk: [CapturedInkPatch] {
        guard !capturedInk.isEmpty else { return [] }
        var shown = Set(strokes.map(\.id))
        if let id = activeStroke?.id { shown.insert(id) }
        return capturedInk.filter { patch in patch.strokeID.map { shown.contains($0) } ?? true }
    }

    /// Removes and returns the page ink.
    private mutating func takePageInk() -> [CapturedInkPatch] {
        let page = capturedInk.filter { $0.strokeID == nil }
        capturedInk.removeAll { $0.strokeID == nil }
        return page
    }

    /// Clears the redo stack and forgets ink of strokes that can no longer come back.
    private mutating func dropRedo() {
        guard !redoStack.isEmpty else { return }
        redoStack.removeAll()
        pruneUnreachableInk()
    }

    private mutating func pruneUnreachableInk() {
        guard capturedInk.contains(where: { $0.strokeID != nil }) else { return }
        let reachable = reachableStrokeIDs()
        let before = capturedInk.count
        capturedInk.removeAll { patch in patch.strokeID.map { !reachable.contains($0) } ?? false }
        if capturedInk.count != before { capturedInkEpoch += 1 }
    }

    /// Strokes on the canvas, in progress, or restorable by undo / redo.
    private func reachableStrokeIDs() -> Set<UUID> {
        var ids = Set(strokes.map(\.id))
        if let id = activeStroke?.id { ids.insert(id) }
        for change in undoStack + redoStack {
            switch change {
            case .added(let s): ids.insert(s.id)
            case .cleared(let old, _): for s in old { ids.insert(s.id) }
            }
        }
        return ids
    }

    /// Serializes the document (including history) as JSON.
    public func encoded() throws -> Data {
        try JSONEncoder().encode(self)
    }

    /// Restores a document from `encoded()` output.
    public static func decoded(from data: Data) throws -> CanvasDocument {
        try JSONDecoder().decode(CanvasDocument.self, from: data)
    }
}
