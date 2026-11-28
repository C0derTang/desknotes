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

    @Test func labelAnchorUsesWristWhenDrawable() {
        let wrist = JointPoint(location: Vec2(0.3, 0.6), confidence: 1)
        #expect(HandSkeleton.labelAnchor(hand([.wrist: wrist])) == Vec2(0.3, 0.6))
    }

    @Test func labelAnchorFallsBackToCentroidWhenWristLow() {
        let low = JointPoint(location: Vec2(0.5, 1.2), confidence: 0)
        let h = hand([.wrist: low])
        let drawable = HandSkeleton.drawableJoints(h)
        var sum = Vec2.zero
        for d in drawable { sum += d.location }
        let expected = sum / Double(drawable.count)
        let anchor = HandSkeleton.labelAnchor(h)
        #expect(anchor != nil)
        #expect(anchor?.x == expected.x)
        #expect(anchor?.y == expected.y)
    }

    @Test func labelAnchorNilWhenNoJointDrawable() {
        let none = Dictionary(
            uniqueKeysWithValues: HandJoint.allCases.map { ($0, JointPoint(location: Vec2(0.5, 0.5), confidence: 0)) })
        #expect(HandSkeleton.labelAnchor(HandObservation(joints: none)) == nil)
    }

    @Test func roleLabels() {
        #expect(HandSkeleton.roleLabel(.penGrip) == "pen")
        #expect(HandSkeleton.roleLabel(.pointing(fingers: [.index, .middle])) == "point ×2")
        #expect(HandSkeleton.roleLabel(.idle) == "idle")
        #expect(HandSkeleton.roleLabel(nil) == "idle")
    }
}
