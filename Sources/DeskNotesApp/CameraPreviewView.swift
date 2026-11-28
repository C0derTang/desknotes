import DeskNotesCore
import SwiftUI

/// Shows the latest analysis frame with the debug overlay, the calibration quad and the marker color picker.
/// All overlays share the image's extent, so image space maps onto the view as `p * size`.
struct CameraPreviewView: View {
    @EnvironmentObject var model: AppModel
    @ObservedObject var tracking: TrackingState

    private var aspect: CGFloat {
        guard let s = tracking.snapshot?.imageSize, s.y > 0 else { return 4.0 / 3.0 }
        return CGFloat(s.x / s.y)
    }

    var body: some View {
        ZStack {
            Rectangle().fill(.black.opacity(0.85))
            if let image = tracking.previewImage {
                Image(decorative: image, scale: 1).resizable()
            } else {
                placeholder
            }
            if model.showDebugOverlay, let snapshot = tracking.snapshot {
                DebugOverlayView(
                    snapshot: snapshot, mapping: model.deskMapping, contact: model.trackingSettings.contact
                )
                .allowsHitTesting(false)
            }
            if model.showDebugOverlay || model.isEditingCalibration {
                CalibrationOverlayView()
            }
            if model.isPickingMarkerColor {
                ColorPickOverlay()
            }
        }
        .aspectRatio(aspect, contentMode: .fit)
        .clipShape(RoundedRectangle(cornerRadius: 10))
    }

    @ViewBuilder private var placeholder: some View {
        VStack(spacing: 6) {
            switch model.cameraStatus {
            case .starting:
                ProgressView().controlSize(.small)
                Text("Starting camera…").font(.caption)
            case .denied:
                Image(systemName: "lock.fill").font(.title2)
                Text("Camera access denied").font(.caption)
            case .failed(let message):
                Image(systemName: "exclamationmark.triangle").font(.title2)
                Text(message).font(.caption).multilineTextAlignment(.center)
            case .idle, .running:
                Image(systemName: "video.slash").font(.title2)
                Text(model.showCameraPreview ? "No camera frames" : "Preview off").font(.caption)
            }
        }
        .foregroundStyle(.white.opacity(0.7))
        .padding(8)
    }
}

/// Transparent layer that samples the marker color where the user clicks.
private struct ColorPickOverlay: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        GeometryReader { geo in
            Color.white.opacity(0.001)
                .contentShape(Rectangle())
                .onTapGesture(coordinateSpace: .local) { loc in
                    guard geo.size.width > 0, geo.size.height > 0 else { return }
                    model.pickMarkerColor(
                        atNormalized: Vec2(Double(loc.x / geo.size.width), Double(loc.y / geo.size.height)))
                }
                .overlay(alignment: .top) {
                    Label("Click the marker", systemImage: "eyedropper")
                        .font(.caption2)
                        .padding(.horizontal, 6).padding(.vertical, 3)
                        .background(.ultraThinMaterial, in: Capsule())
                        .padding(6)
                        .allowsHitTesting(false)
                }
        }
    }
}
