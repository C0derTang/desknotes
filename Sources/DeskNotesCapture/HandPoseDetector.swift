import CoreGraphics
import CoreVideo
import DeskNotesCore
import Vision

import enum DeskNotesCore.Chirality

/// Runs Vision hand-pose detection and converts results to Core's `HandObservation` (image space, top-left).
public final class HandPoseDetector: @unchecked Sendable {
    public let maxHands: Int
    private let lock = NSLock()
    private let request = VNDetectHumanHandPoseRequest()
    private let sequenceHandler = VNSequenceRequestHandler()

    /// Creates a detector that reuses one Vision request and sequence handler across calls (thread-safe).
    public init(maxHands: Int = 2) {
        self.maxHands = maxHands
        request.maximumHandCount = maxHands
    }

    /// Runs VNDetectHumanHandPoseRequest. Returns observations in IMAGE SPACE (top-left origin).
    public func detect(in pixelBuffer: CVPixelBuffer) throws -> [HandObservation] {
        try lock.withLock {
            try sequenceHandler.perform([request], on: pixelBuffer)
            return collect()
        }
    }

    /// Same as `detect(in:)` for a `CGImage`.
    public func detect(in cgImage: CGImage) throws -> [HandObservation] {
        try lock.withLock {
            try sequenceHandler.perform([request], on: cgImage)
            return collect()
        }
    }

    private func collect() -> [HandObservation] {
        (request.results ?? []).compactMap(Self.observation(from:))
    }

    // MARK: - Pure mappings

    /// Vision point (normalized, bottom-left origin) → image space (top-left origin). The only y flip in the app.
    public static func imagePoint(fromVision x: Double, _ y: Double) -> Vec2 {
        Vec2(x, 1 - y)
    }

    /// Maps a Vision joint name to `HandJoint` (nil for unknown names).
    public static func joint(from name: VNHumanHandPoseObservation.JointName) -> HandJoint? {
        switch name {
        case .wrist: .wrist
        case .thumbCMC: .thumbCMC
        case .thumbMP: .thumbMP
        case .thumbIP: .thumbIP
        case .thumbTip: .thumbTip
        case .indexMCP: .indexMCP
        case .indexPIP: .indexPIP
        case .indexDIP: .indexDIP
        case .indexTip: .indexTip
        case .middleMCP: .middleMCP
        case .middlePIP: .middlePIP
        case .middleDIP: .middleDIP
        case .middleTip: .middleTip
        case .ringMCP: .ringMCP
        case .ringPIP: .ringPIP
        case .ringDIP: .ringDIP
        case .ringTip: .ringTip
        case .littleMCP: .littleMCP
        case .littlePIP: .littlePIP
        case .littleDIP: .littleDIP
        case .littleTip: .littleTip
        default: nil
        }
    }

    /// Maps Vision chirality to Core chirality.
    public static func chirality(from c: VNChirality) -> Chirality {
        switch c {
        case .left: .left
        case .right: .right
        default: .unknown
        }
    }

    static func observation(from vn: VNHumanHandPoseObservation) -> HandObservation? {
        guard let points = try? vn.recognizedPoints(.all) else { return nil }
        var joints: [HandJoint: JointPoint] = [:]
        for (name, p) in points {
            guard let joint = joint(from: name) else { continue }
            joints[joint] = JointPoint(
                location: imagePoint(fromVision: Double(p.location.x), Double(p.location.y)), confidence: p.confidence)
        }
        guard !joints.isEmpty else { return nil }
        return HandObservation(chirality: chirality(from: vn.chirality), joints: joints, confidence: vn.confidence)
    }
}
