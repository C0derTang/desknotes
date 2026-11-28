// CONTRACT FILE — shared by every module. Change only via an issue that is explicitly about contracts.
//
// Coordinate conventions (used everywhere in DeskNotes):
// - "Image space" = normalized camera-frame coordinates, origin TOP-LEFT, x right, y down, both in [0, 1].
//   Vision returns bottom-left-origin points; the capture adapter flips them before they reach Core.
// - "Pixel space" = image space multiplied by the frame's pixel size. Use pixel space for any distance or
//   angle computation, because normalized x and y have different physical scales on a 4:3 frame.
// - "Desk space" = normalized coordinates of the calibrated desk/paper region, origin top-left, [0, 1]²
//   (produced by a DeskMapping from image space).
// - "Canvas space" = document coordinates in points; the viewport maps canvas space to the screen.

import Foundation

public typealias Vec2 = SIMD2<Double>

extension SIMD2 where Scalar == Double {
    @inlinable public var length: Double { (x * x + y * y).squareRoot() }
    @inlinable public var lengthSquared: Double { x * x + y * y }

    /// Unit vector in the same direction, or `.zero` when the length is ~0.
    @inlinable public var normalized: Vec2 {
        let l = length
        return l > 1e-12 ? self / l : .zero
    }

    @inlinable public func dot(_ o: Vec2) -> Double { x * o.x + y * o.y }
    /// z-component of the 2D cross product.
    @inlinable public func cross(_ o: Vec2) -> Double { x * o.y - y * o.x }
    @inlinable public func distance(to o: Vec2) -> Double { (self - o).length }
    /// Counter-clockwise perpendicular (in a y-down space this appears clockwise on screen).
    @inlinable public var perpendicular: Vec2 { Vec2(-y, x) }

    @inlinable public static func lerp(_ a: Vec2, _ b: Vec2, _ t: Double) -> Vec2 { a + (b - a) * t }
}

/// Maps camera image space to desk space. Implemented by the geometry module (homography).
public protocol DeskMapping: Sendable {
    /// Image space (normalized, top-left) → desk space (normalized, top-left). May return points outside [0, 1].
    func deskPoint(fromImage p: Vec2) -> Vec2
    /// Desk space → image space (inverse mapping).
    func imagePoint(fromDesk p: Vec2) -> Vec2
}

/// Identity mapping: the whole camera frame is the desk.
public struct IdentityDeskMapping: DeskMapping {
    public init() {}
    public func deskPoint(fromImage p: Vec2) -> Vec2 { p }
    public func imagePoint(fromDesk p: Vec2) -> Vec2 { p }
}
