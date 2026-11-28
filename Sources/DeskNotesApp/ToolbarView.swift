import DeskNotesCore
import SwiftUI

/// Toolbar content: pen colors and width, history, view, export, recording, debug overlay and inspector toggle.
struct ToolbarView: ToolbarContent {
    @EnvironmentObject var model: AppModel

    private static let palette: [(String, RGBAColor)] = [
        ("Black", .black), ("Blue", .blue), ("Red", .red), ("Green", .green),
    ]

    var body: some ToolbarContent {
        ToolbarItemGroup(placement: .principal) {
            HStack(spacing: 8) {
                ForEach(Self.palette, id: \.0) { name, color in
                    Button {
                        model.penColor = color
                    } label: {
                        Circle()
                            .fill(CanvasRenderer.color(color))
                            .frame(width: 16, height: 16)
                            .overlay(
                                Circle().strokeBorder(.primary.opacity(model.penColor == color ? 0.9 : 0), lineWidth: 2)
                                    .padding(-3))
                    }
                    .buttonStyle(.plain)
                    .help(name)
                }
                Divider().frame(height: 16)
                Image(systemName: "scribble").foregroundStyle(.secondary)
                Slider(value: $model.penWidth, in: 1...12).frame(width: 110).help("Pen width")
                Text("\(Int(model.penWidth)) pt").monospacedDigit().foregroundStyle(.secondary).frame(width: 40)
            }
        }
        ToolbarItemGroup(placement: .primaryAction) {
            Button {
                model.undo()
            } label: {
                Label("Undo", systemImage: "arrow.uturn.backward")
            }
            .disabled(!model.document.canUndo)
            Button {
                model.redo()
            } label: {
                Label("Redo", systemImage: "arrow.uturn.forward")
            }
            .disabled(!model.document.canRedo)
            Button {
                model.clear()
            } label: {
                Label("Clear", systemImage: "trash")
            }
            .disabled(model.document.strokes.isEmpty)
            Button {
                model.fitToContent()
            } label: {
                Label("Fit to Content", systemImage: "arrow.up.left.and.down.right.magnifyingglass")
            }
            Menu {
                Button("Export PNG…") { Export.savePNG(model.document) }
                Button("Export SVG…") { Export.saveSVG(model.document) }
            } label: {
                Label("Export", systemImage: "square.and.arrow.up")
            }
            .disabled(model.document.strokes.isEmpty)
            Button {
                model.toggleRecording()
            } label: {
                Label(
                    model.isRecording ? "Stop Recording" : "Record",
                    systemImage: model.isRecording ? "stop.circle.fill" : "record.circle")
            }
            .foregroundStyle(model.isRecording ? Color.red : Color.primary)
            .disabled(!model.isRecording && model.cameraStatus != .running)
            .help(model.isRecording ? "Stop recording camera frames" : "Record camera frames for offline replay")
            Toggle(isOn: $model.showDebugOverlay) {
                Label("Debug Overlay", systemImage: "scope")
            }
            .help("Show tracking debug overlay on the camera preview")
            Button {
                model.showInspector.toggle()
            } label: {
                Label("Inspector", systemImage: "sidebar.trailing")
            }
        }
    }
}
