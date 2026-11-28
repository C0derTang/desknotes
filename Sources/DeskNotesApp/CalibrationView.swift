import DeskNotesCore
import SwiftUI

/// Calibration controls for the inspector: detect paper, edit corners, whole frame, rotation and mirror.
struct CalibrationView: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        HStack {
            Button("Detect Paper", systemImage: "doc.viewfinder") { model.detectPaper() }
                .disabled(model.isDetectingPaper || model.cameraStatus != .running)
            Button("Whole Frame", systemImage: "rectangle.dashed") { model.useWholeFrame() }
        }
        Toggle("Edit corners on preview", isOn: $model.isEditingCalibration)
        HStack {
            Button("Rotate", systemImage: "rotate.right") { model.rotateCalibration() }
            Text("\(model.calibration.rotationQuarterTurns * 90)°").monospacedDigit().foregroundStyle(.secondary)
            Spacer()
            Toggle("Mirror", isOn: Binding(get: { model.calibration.mirrored }, set: { _ in model.toggleMirror() }))
        }
        Text(model.calibration.corners == nil ? "Desk = whole camera frame" : "Desk = calibrated quad")
            .font(.caption).foregroundStyle(.secondary)
        if let message = model.calibrationMessage {
            Text(message).font(.caption).foregroundStyle(.secondary)
        }
    }
}

/// Draws the desk quad over the preview (with a marker at the desk's top-left after rotation/mirror) and, while
/// editing, four draggable corner handles. Corners are committed when a drag ends.
struct CalibrationOverlayView: View {
    @EnvironmentObject var model: AppModel
    /// Corners being dragged (image space), nil when not dragging.
    @State private var draft: [Vec2]?

    private static let wholeFrame = [Vec2(0, 0), Vec2(1, 0), Vec2(1, 1), Vec2(0, 1)]

    var body: some View {
        GeometryReader { geo in
            let size = geo.size
            let corners = draft ?? model.calibration.corners ?? Self.wholeFrame
            ZStack {
                Canvas { ctx, _ in
                    var quad = Path()
                    quad.addLines(corners.map { view($0, size) })
                    quad.closeSubpath()
                    ctx.stroke(
                        quad, with: .color(.yellow.opacity(0.9)),
                        style: StrokeStyle(lineWidth: 1.5, dash: model.calibration.corners == nil ? [5, 4] : []))
                    if draft == nil {
                        // Desk-space origin (top-left of the canvas), so rotation and mirroring are visible.
                        let o = view(model.deskMapping.imagePoint(fromDesk: Vec2(0.04, 0.04)), size)
                        ctx.fill(
                            Path(ellipseIn: CGRect(x: o.x - 4, y: o.y - 4, width: 8, height: 8)), with: .color(.yellow))
                    }
                }
                .allowsHitTesting(false)
                if model.isEditingCalibration {
                    ForEach(0..<4, id: \.self) { i in
                        Circle()
                            .fill(.yellow.opacity(0.35))
                            .overlay(Circle().strokeBorder(.yellow, lineWidth: 2))
                            .frame(width: 18, height: 18)
                            .position(view(corners[i], size))
                            .gesture(
                                DragGesture(minimumDistance: 0, coordinateSpace: .named("calibration"))
                                    .onChanged { g in
                                        var d = draft ?? corners
                                        d[i] = Vec2(
                                            min(max(Double(g.location.x / size.width), 0), 1),
                                            min(max(Double(g.location.y / size.height), 0), 1))
                                        draft = d
                                    }
                                    .onEnded { _ in
                                        if let d = draft { model.setCalibrationCorners(d) }
                                        draft = nil
                                    })
                    }
                }
            }
        }
        .coordinateSpace(.named("calibration"))
    }

    private func view(_ p: Vec2, _ size: CGSize) -> CGPoint {
        CGPoint(x: p.x * Double(size.width), y: p.y * Double(size.height))
    }
}
