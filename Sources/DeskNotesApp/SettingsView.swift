import AVFoundation
import DeskNotesCapture
import DeskNotesCore
import SwiftUI

/// Inspector: camera, pen-down / pen-tip / contact settings, calibration, preview with debug overlay, recording.
struct SettingsView: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        Form {
            Section("Camera") {
                if model.cameras.isEmpty {
                    Label("No camera found", systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.secondary)
                } else {
                    Picker("Device", selection: $model.selectedCameraID) {
                        ForEach(model.cameras) { cam in
                            Text(cam.isDeskView ? "\(cam.name) (Desk View)" : cam.name).tag(Optional(cam.id))
                        }
                    }
                }
                Picker("Frame rate", selection: $model.frameRate) {
                    Text("30 fps (sharper)").tag(FrameRatePolicy.locked30)
                    Text("Auto (brighter)").tag(FrameRatePolicy.auto)
                }
                Button("Refresh Devices", systemImage: "arrow.clockwise") { model.refreshCameras() }
                cameraStatusRow
            }
            Section("Display") {
                Toggle("Camera preview", isOn: $model.showCameraPreview)
                Toggle("Debug overlay", isOn: $model.showDebugOverlay)
            }
            if model.showCameraPreview {
                Section("Preview") {
                    CameraPreviewView(tracking: model.tracking)
                    if model.showDebugOverlay { DebugStatsView(tracking: model.tracking) }
                }
            }
            Section("Calibration") { CalibrationView() }
            Section("Pen Down") {
                Picker("Mode", selection: $model.trackingSettings.penDownMode) {
                    Text("Auto").tag(PenDownMode.auto)
                    Text("While gripping").tag(PenDownMode.whileGripping)
                    Text("Hold Space").tag(PenDownMode.external)
                }
                if model.trackingSettings.penDownMode == .external {
                    Label(
                        model.spaceHeld ? "Space held — inking" : "Hold Space to ink",
                        systemImage: model.spaceHeld ? "pencil.tip.crop.circle.fill" : "space"
                    )
                    .font(.caption).foregroundStyle(model.spaceHeld ? .primary : .secondary)
                }
            }
            Section("Pen Tip") {
                Picker("Detection", selection: $model.trackingSettings.tip.mode) {
                    Text("Auto").tag(TipDetectionMode.auto)
                    Text("Color marker").tag(TipDetectionMode.colorMarker)
                }
                if model.trackingSettings.tip.mode == .colorMarker {
                    HStack {
                        let c = model.trackingSettings.tip.markerColor
                        RoundedRectangle(cornerRadius: 4)
                            .fill(
                                Color(.sRGB, red: Double(c.r) / 255, green: Double(c.g) / 255, blue: Double(c.b) / 255)
                            )
                            .frame(width: 22, height: 16)
                            .overlay(RoundedRectangle(cornerRadius: 4).strokeBorder(.secondary))
                        Text("\(c.r), \(c.g), \(c.b)").monospacedDigit().foregroundStyle(.secondary)
                        Spacer()
                        Button(model.isPickingMarkerColor ? "Cancel" : "Pick from Preview", systemImage: "eyedropper") {
                            model.isPickingMarkerColor.toggle()
                        }
                        .disabled(!model.showCameraPreview)
                    }
                    LabeledSlider(
                        title: "Tolerance", value: $model.trackingSettings.tip.markerTolerance, range: 0.02...0.5)
                }
            }
            Section("Contact Thresholds") {
                LabeledSlider(title: "Down", value: $model.trackingSettings.contact.downThreshold, range: 0.1...0.99)
                LabeledSlider(title: "Up", value: $model.trackingSettings.contact.upThreshold, range: 0.01...0.94)
                Stepper(
                    "Frames to down: \(model.trackingSettings.contact.framesToDown)",
                    value: $model.trackingSettings.contact.framesToDown, in: 1...10)
                Stepper(
                    "Frames to up: \(model.trackingSettings.contact.framesToUp)",
                    value: $model.trackingSettings.contact.framesToUp, in: 1...10)
            }
            Section("Experimental") {
                Toggle("Capture real ink (experimental)", isOn: $model.trackingSettings.captureInk)
                Text(
                    "Shows the ink the camera sees on the paper in place of the tracked strokes it belongs to. "
                        + "Changing it restarts tracking; captured ink stays on the canvas."
                )
                .font(.caption).foregroundStyle(.secondary)
            }
            Section("Recording") {
                Toggle("Record full-resolution frames", isOn: $model.recordFullResolution)
                    .disabled(model.isRecording)
                Text(
                    "Full-resolution frames take roughly 1 to 1.5 GB of disk per minute "
                        + "(about 13 to 26 MB/s at 30 fps, more for noisy scenes)."
                )
                .font(.caption).foregroundStyle(.secondary)
                Button(
                    model.isRecording ? "Stop Recording" : "Record Frames",
                    systemImage: model.isRecording ? "stop.circle.fill" : "record.circle"
                ) { model.toggleRecording() }
                .disabled(!model.isRecording && model.cameraStatus != .running)
                if let message = model.recordingMessage {
                    Text(message).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                }
            }
        }
        .formStyle(.grouped)
    }

    @ViewBuilder private var cameraStatusRow: some View {
        switch model.cameraStatus {
        case .denied:
            VStack(alignment: .leading, spacing: 6) {
                Label(
                    "Camera access is denied. Allow DeskNotes in System Settings › Privacy & Security › Camera.",
                    systemImage: "lock"
                )
                .font(.caption).foregroundStyle(.secondary)
                Button("Open System Settings") { model.openCameraPrivacySettings() }
            }
        case .failed(let message):
            VStack(alignment: .leading, spacing: 6) {
                Label(message, systemImage: "exclamationmark.triangle").font(.caption).foregroundStyle(.secondary)
                Button("Retry", systemImage: "arrow.clockwise") { model.restartCapture() }
            }
        case .starting:
            Label("Starting…", systemImage: "hourglass").font(.caption).foregroundStyle(.secondary)
        case .running:
            Label("Tracking", systemImage: "dot.radiowaves.left.and.right").font(.caption).foregroundStyle(.secondary)
        case .idle:
            EmptyView()
        }
    }
}

/// Slider with a title and a numeric readout. While dragging it edits a local draft and commits to `value` only when
/// the drag ends, so the tracking pipeline is rebuilt once per adjustment instead of on every tick.
struct LabeledSlider: View {
    let title: String
    @Binding var value: Double
    let range: ClosedRange<Double>
    @State private var draft: Double?
    @State private var isEditing = false

    var body: some View {
        HStack {
            Text(title).frame(width: 64, alignment: .leading)
            Slider(
                value: Binding(
                    get: { draft ?? value },
                    set: { newValue in
                        // Changes outside a drag (keyboard / accessibility) commit immediately.
                        if isEditing { draft = newValue } else { value = newValue }
                    }),
                in: range
            ) { editing in
                isEditing = editing
                if !editing, let d = draft {
                    value = d
                    draft = nil
                }
            }
            Text(String(format: "%.2f", draft ?? value)).monospacedDigit().foregroundStyle(.secondary).frame(width: 36)
        }
    }
}
