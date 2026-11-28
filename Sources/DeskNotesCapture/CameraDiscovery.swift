import AVFoundation

/// A video capture device the app can use.
public struct CameraInfo: Sendable, Hashable, Identifiable {
    /// The device's `uniqueID`.
    public let id: String
    public let name: String
    public let isDeskView: Bool

    public init(id: String, name: String, isDeskView: Bool) {
        self.id = id
        self.name = name
        self.isDeskView = isDeskView
    }
}

/// Camera enumeration and authorization helpers.
public enum CameraDiscovery {
    /// Desk View cameras first, then other video devices (fallback for testing with a normal webcam).
    public static func availableCameras() -> [CameraInfo] {
        let desk = AVCaptureDevice.DiscoverySession(
            deviceTypes: [.deskViewCamera], mediaType: .video, position: .unspecified
        ).devices
        let others = AVCaptureDevice.DiscoverySession(
            deviceTypes: [.builtInWideAngleCamera, .external], mediaType: .video, position: .unspecified
        ).devices
        var seen = Set<String>()
        var result: [CameraInfo] = []
        for device in desk where seen.insert(device.uniqueID).inserted {
            result.append(CameraInfo(id: device.uniqueID, name: device.localizedName, isDeskView: true))
        }
        for device in others where seen.insert(device.uniqueID).inserted {
            result.append(CameraInfo(id: device.uniqueID, name: device.localizedName, isDeskView: false))
        }
        return result
    }

    /// Current camera authorization status.
    public static func authorizationStatus() -> AVAuthorizationStatus {
        AVCaptureDevice.authorizationStatus(for: .video)
    }

    /// Prompts for camera access if undetermined; returns whether access is granted.
    public static func requestAccess() async -> Bool {
        await AVCaptureDevice.requestAccess(for: .video)
    }
}
