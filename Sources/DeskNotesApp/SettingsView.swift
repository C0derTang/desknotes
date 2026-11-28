import AVFoundation
import DeskNotesCapture
import SwiftUI

/// Inspector: camera preview and camera/debug settings.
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
                Button("Refresh Devices", systemImage: "arrow.clockwise") { model.refreshCameras() }
                if CameraDiscovery.authorizationStatus() == .denied {
                    Label("Camera access denied in System Settings", systemImage: "lock")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            Section("Display") {
                Toggle("Camera preview", isOn: $model.showCameraPreview)
                Toggle("Debug overlay", isOn: $model.showDebugOverlay)
            }
            if model.showCameraPreview {
                Section("Preview") { CameraPreviewView() }
            }
        }
        .formStyle(.grouped)
    }
}
