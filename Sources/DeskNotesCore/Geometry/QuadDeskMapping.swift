import Foundation

/// DeskMapping backed by a homography from an image-space quad to the unit square.
public struct QuadDeskMapping: DeskMapping, Codable, Equatable {
    /// Corners in image space, order: top-left, top-right, bottom-right, bottom-left (desk space orientation).
    public let corners: [Vec2]
    private let forward: Homography
    private let backward: Homography

    private enum CodingKeys: String, CodingKey { case corners }

    /// Builds a mapping from 4 convex corners (TL, TR, BR, BL); nil if degenerate.
    public init?(corners: [Vec2]) {
        guard corners.count == 4, QuadGeometry.isConvex(corners),
            let h = Homography(from: corners, to: QuadDeskMapping.unitSquare),
            let inv = h.inverse
        else { return nil }
        self.corners = corners
        self.forward = h
        self.backward = inv
    }

    /// Decodes the corners and rebuilds the homography; throws if they are degenerate.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let corners = try c.decode([Vec2].self, forKey: .corners)
        guard let q = QuadDeskMapping(corners: corners) else {
            throw DecodingError.dataCorruptedError(
                forKey: .corners, in: c, debugDescription: "Degenerate quad")
        }
        self = q
    }

    /// Encodes only the corners.
    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(corners, forKey: .corners)
    }

    /// Image space to desk space.
    public func deskPoint(fromImage p: Vec2) -> Vec2 { forward.apply(p) }

    /// Desk space to image space.
    public func imagePoint(fromDesk p: Vec2) -> Vec2 { backward.apply(p) }

    /// Aspect ratio (width/height) of the quad estimated from its edge lengths in pixel space given the frame size.
    public func estimatedAspect(imageSize: Vec2) -> Double {
        let px = corners.map { $0 * imageSize }
        let width = (px[0].distance(to: px[1]) + px[3].distance(to: px[2])) / 2
        let height = (px[0].distance(to: px[3]) + px[1].distance(to: px[2])) / 2
        return height > 1e-12 ? width / height : 1
    }

    private static let unitSquare = [Vec2(0, 0), Vec2(1, 0), Vec2(1, 1), Vec2(0, 1)]
}

/// Helpers for four-point quads in image space.
public enum QuadGeometry {
    /// Sort 4 arbitrary points into TL, TR, BR, BL order (image space, y down).
    public static func orderCorners(_ pts: [Vec2]) -> [Vec2]? {
        guard pts.count == 4, pts.allSatisfy({ $0.x.isFinite && $0.y.isFinite }) else { return nil }
        let center = pts.reduce(Vec2.zero, +) / 4
        // In y-down space, increasing atan2 angle runs clockwise on screen: TL -> TR -> BR -> BL.
        let sorted = pts.sorted { atan2($0.y - center.y, $0.x - center.x) < atan2($1.y - center.y, $1.x - center.x) }
        var start = 0
        for i in 1..<4 where sorted[i].x + sorted[i].y < sorted[start].x + sorted[start].y { start = i }
        return (0..<4).map { sorted[(start + $0) % 4] }
    }

    /// True if the quad is convex and non-degenerate (area > epsilon).
    public static func isConvex(_ corners: [Vec2]) -> Bool {
        guard corners.count == 4, corners.allSatisfy({ $0.x.isFinite && $0.y.isFinite }) else { return false }
        var sign = 0.0
        var area2 = 0.0
        for i in 0..<4 {
            let a = corners[i], b = corners[(i + 1) % 4], c = corners[(i + 2) % 4]
            let z = (b - a).cross(c - b)
            if abs(z) < 1e-12 { return false }
            if sign == 0 { sign = z.sign == .minus ? -1 : 1 } else if (z < 0) != (sign < 0) { return false }
            area2 += a.cross(b)
        }
        return abs(area2) / 2 > 1e-9
    }
}
