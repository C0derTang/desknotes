import Foundation
import Testing

@testable import DeskNotesCore

@Suite struct HandSkeletonTests {
    /// Hand with every joint at a distinct location and full confidence, except the overrides.
    private func hand(_ overrides: [HandJoint: JointPoint] = [:]) -> HandObservation {
        var joints: [HandJoint: JointPoint] = [:]
        for (i, joint) in HandJoint.allCases.enumerated() {
            joints[joint] = JointPoint(location: Vec2(0.1 + 0.03 * Double(i), 0.5), confidence: 1)
        }
        for (joint, point) in overrides { joints[joint] = point }
        return HandObservation(joints: joints)
    }

    @Test func dropsJointsBelowMinConfidence() {
        let low = JointPoint(location: Vec2(0.4, 0.4), confidence: 0)
        let edge = JointPoint(location: Vec2(0.4, 0.4), confidence: Float(HandMetrics.minJointConfidence))
        let joints = HandSkeleton.drawableJoints(hand([.indexTip: low, .middleTip: edge]))
        let names = joints.map { $0.joint }
        #expect(!names.contains(.indexTip))
        #expect(names.contains(.middleTip))
        #expect(joints.count == HandJoint.allCases.count - 1)
    }

    @Test func keepsJointsSlightlyOutsideFrame() {
        let outside = JointPoint(location: Vec2(0.5, 1.04), confidence: 0.9)
        let joints = HandSkeleton.drawableJoints(hand([.wrist: outside]))
        let wrist = joints.first { $0.joint == .wrist }
        #expect(wrist?.location == Vec2(0.5, 1.04))
    }

    @Test func dropsNonFiniteJoints() {
        let bad = JointPoint(location: Vec2(Double.nan, 0.5), confidence: 1)
        let joints = HandSkeleton.drawableJoints(hand([.thumbTip: bad]))
        #expect(!joints.contains { $0.joint == .thumbTip })
    }

    @Test func boneDrawnOnlyWhenBothEndsQualify() {
        let low = JointPoint(location: Vec2(0.2, 0.2), confidence: 0)
        let all = HandSkeleton.bones.count
        let withLow = HandSkeleton.drawableBones(hand([.indexPIP: low]))
        // indexPIP sits on two bones (indexMCP–indexPIP and indexPIP–indexDIP), so both must vanish.
        #expect(withLow.count == all - 2)
        #expect(HandSkeleton.drawableBones(hand()).count == all)
    }

    @Test func roleLabels() {
        #expect(HandSkeleton.roleLabel(.penGrip) == "pen")
        #expect(HandSkeleton.roleLabel(.pointing(fingers: [.index, .middle])) == "point ×2")
        #expect(HandSkeleton.roleLabel(.idle) == "idle")
        #expect(HandSkeleton.roleLabel(nil) == "idle")
    }
}
