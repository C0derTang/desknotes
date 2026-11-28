// CONTRACT FILE — shared by every module. Change only via an issue that is explicitly about contracts.

import Foundation

/// The 21 hand landmarks, matching Vision's `VNHumanHandPoseObservation.JointName` set.
public enum HandJoint: String, CaseIterable, Sendable, Codable, Hashable {
    case wrist
    case thumbCMC, thumbMP, thumbIP, thumbTip
    case indexMCP, indexPIP, indexDIP, indexTip
    case middleMCP, middlePIP, middleDIP, middleTip
    case ringMCP, ringPIP, ringDIP, ringTip
    case littleMCP, littlePIP, littleDIP, littleTip
}

public enum Finger: String, CaseIterable, Sendable, Codable, Hashable {
    case thumb, index, middle, ring, little

    /// Joints from the base of the finger to its tip.
    public var joints: [HandJoint] {
        switch self {
        case .thumb: [.thumbCMC, .thumbMP, .thumbIP, .thumbTip]
        case .index: [.indexMCP, .indexPIP, .indexDIP, .indexTip]
        case .middle: [.middleMCP, .middlePIP, .middleDIP, .middleTip]
        case .ring: [.ringMCP, .ringPIP, .ringDIP, .ringTip]
        case .little: [.littleMCP, .littlePIP, .littleDIP, .littleTip]
        }
    }

    public var tip: HandJoint { joints[3] }
}

public enum Chirality: String, Sendable, Codable, Hashable {
    case left, right, unknown
}

public struct JointPoint: Sendable, Codable, Equatable, Hashable {
    /// Image space (normalized, top-left origin).
    public var location: Vec2
    /// Vision confidence in [0, 1].
    public var confidence: Float

    public init(location: Vec2, confidence: Float) {
        self.location = location
        self.confidence = confidence
    }
}

/// One detected hand in one frame.
public struct HandObservation: Sendable, Codable, Equatable {
    public var chirality: Chirality
    /// Detected joints. Missing keys = joint not reported.
    public var joints: [HandJoint: JointPoint]
    /// Overall observation confidence in [0, 1].
    public var confidence: Float

    public init(chirality: Chirality = .unknown, joints: [HandJoint: JointPoint], confidence: Float = 1) {
        self.chirality = chirality
        self.joints = joints
        self.confidence = confidence
    }

    /// Joint location in image space if present with at least `minConfidence`.
    public func point(_ joint: HandJoint, minConfidence: Float = 0.3) -> Vec2? {
        guard let j = joints[joint], j.confidence >= minConfidence else { return nil }
        return j.location
    }
}
