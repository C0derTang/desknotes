import SwiftUI

/// Shows the latest camera frame published in `AppModel.previewImage`.
struct CameraPreviewView: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        ZStack {
            Rectangle().fill(.black.opacity(0.85))
            if let image = model.previewImage {
                Image(decorative: image, scale: 1).resizable().scaledToFit()
            } else {
                VStack(spacing: 6) {
                    Image(systemName: "video.slash").font(.title2)
                    Text("No camera frames").font(.caption)
                }
                .foregroundStyle(.white.opacity(0.6))
            }
            if model.showDebugOverlay {
                VStack {
                    HStack {
                        Label("Debug overlay", systemImage: "scope")
                            .font(.caption2)
                            .padding(.horizontal, 6).padding(.vertical, 3)
                            .background(.ultraThinMaterial, in: Capsule())
                        Spacer()
                    }
                    Spacer()
                }
                .padding(8)
            }
        }
        .aspectRatio(4.0 / 3.0, contentMode: .fit)
        .clipShape(RoundedRectangle(cornerRadius: 10))
    }
}
