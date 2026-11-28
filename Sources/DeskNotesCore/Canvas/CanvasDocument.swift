import Foundation

/// The drawing: committed strokes, at most one in-progress stroke, and undo/redo history.
public struct CanvasDocument: Sendable, Codable, Equatable {
    private enum Change: Sendable, Codable, Equatable {
        case added(Stroke)
        case cleared([Stroke])
    }

    public private(set) var strokes: [Stroke]
    public private(set) var activeStroke: Stroke?
    private var undoStack: [Change]
    private var redoStack: [Change]

    /// Creates an empty document.
    public init() {
        strokes = []
        activeStroke = nil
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
        redoStack.removeAll()
    }

    /// Discards the active stroke without committing it.
    public mutating func cancelStroke() {
        activeStroke = nil
    }

    public var canUndo: Bool { !undoStack.isEmpty }
    public var canRedo: Bool { !redoStack.isEmpty }

    /// Reverts the most recent committed change (a stroke, or a whole `clear()`).
    public mutating func undo() {
        guard let change = undoStack.popLast() else { return }
        switch change {
        case .added: strokes.removeLast()
        case .cleared(let old): strokes = old
        }
        redoStack.append(change)
    }

    /// Re-applies the most recently undone change.
    public mutating func redo() {
        guard let change = redoStack.popLast() else { return }
        switch change {
        case .added(let s): strokes.append(s)
        case .cleared: strokes = []
        }
        undoStack.append(change)
    }

    /// Removes all strokes (and any active stroke) as one undoable step; no-op if there are no strokes.
    public mutating func clear() {
        activeStroke = nil
        guard !strokes.isEmpty else { return }
        undoStack.append(.cleared(strokes))
        redoStack.removeAll()
        strokes = []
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
