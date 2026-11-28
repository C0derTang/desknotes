import Foundation

/// Persistable desk calibration: the paper/desk quad plus orientation fixes. Storage-agnostic (encodes to `Data`).
public struct Calibration: Sendable, Codable, Equatable {
    /// Image-space corners (TL, TR, BR, BL); nil means the whole frame is the desk.
    public var corners: [Vec2]?
    /// Identifier of the camera this calibration was made with.
    public var cameraID: String?
    /// Clockwise quarter turns (0...3) applied to desk space after mapping.
    public var rotationQuarterTurns: Int
    /// Horizontal mirror (x → 1 - x) applied to desk space after mapping, before the rotation.
    public var mirrored: Bool

    /// Creates a calibration; `rotationQuarterTurns` is normalized into 0...3.
    public init(
        corners: [Vec2]? = nil, cameraID: String? = nil, rotationQuarterTurns: Int = 0, mirrored: Bool = false
    ) {
        self.corners = corners
        self.cameraID = cameraID
        self.rotationQuarterTurns = ((rotationQuarterTurns % 4) + 4) % 4
        self.mirrored = mirrored
    }

    /// Builds the image→desk mapping: quad (or identity) homography, then mirror, then rotation.
    public func makeMapping() -> any DeskMapping {
        let base: any DeskMapping
        if let corners, let ordered = QuadGeometry.orderCorners(corners), let quad = QuadDeskMapping(corners: ordered) {
            base = quad
        } else {
            base = IdentityDeskMapping()
        }
        let turns = ((rotationQuarterTurns % 4) + 4) % 4
        if turns == 0 && !mirrored { return base }
        return OrientedDeskMapping(base: base, quarterTurns: turns, mirrored: mirrored)
    }

    /// JSON-encodes the calibration.
    public func encoded() throws -> Data { try JSONEncoder().encode(self) }

    /// Decodes a calibration previously produced by `encoded()`.
    public static func decoded(from data: Data) throws -> Calibration {
        try JSONDecoder().decode(Calibration.self, from: data)
    }
}

/// Wraps a mapping with a desk-space mirror and clockwise quarter-turn rotation about the unit-square center.
struct OrientedDeskMapping: DeskMapping {
    let base: any DeskMapping
    let quarterTurns: Int
    let mirrored: Bool

    func deskPoint(fromImage p: Vec2) -> Vec2 {
        var d = base.deskPoint(fromImage: p)
        if mirrored { d.x = 1 - d.x }
        for _ in 0..<quarterTurns { d = Vec2(1 - d.y, d.x) }
        return d
    }

    func imagePoint(fromDesk p: Vec2) -> Vec2 {
        var d = p
        for _ in 0..<quarterTurns { d = Vec2(d.y, 1 - d.x) }
        if mirrored { d.x = 1 - d.x }
        return base.imagePoint(fromDesk: d)
    }
}
