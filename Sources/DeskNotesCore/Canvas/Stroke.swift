import Foundation

/// Non-premultiplied RGBA color with components in [0, 1].
public struct RGBAColor: Sendable, Codable, Equatable, Hashable {
    public var r: Double
    public var g: Double
    public var b: Double
    public var a: Double

    /// Creates a color from components in [0, 1].
    public init(r: Double, g: Double, b: Double, a: Double = 1) {
        self.r = r
        self.g = g
        self.b = b
        self.a = a
    }

    public static let black = RGBAColor(r: 0, g: 0, b: 0, a: 1)
    public static let blue = RGBAColor(r: 0, g: 0.35, b: 1, a: 1)
    public static let red = RGBAColor(r: 0.9, g: 0.1, b: 0.1, a: 1)
    public static let green = RGBAColor(r: 0.1, g: 0.65, b: 0.2, a: 1)
}

/// One sampled point of a stroke, in canvas space.
public struct StrokePoint: Sendable, Codable, Equatable {
    /// Position in canvas space.
    public var position: Vec2
    /// Sample time in seconds (from `FrameInput.timestamp`).
    public var time: TimeInterval
    /// Line width at this point, in canvas points.
    public var width: Double

    /// Creates a stroke point.
    public init(position: Vec2, time: TimeInterval, width: Double) {
        self.position = position
        self.time = time
        self.width = width
    }
}

/// A polyline of sampled points with a color and base width.
public struct Stroke: Sendable, Codable, Equatable, Identifiable {
    /// Axis-aligned bounding box in canvas space (a nested struct rather than a tuple so `Stroke` stays Codable-friendly).
    public struct Bounds: Sendable, Codable, Equatable {
        public var min: Vec2
        public var max: Vec2

        /// Creates bounds from two corners.
        public init(min: Vec2, max: Vec2) {
            self.min = min
            self.max = max
        }
    }

    public let id: UUID
    public var color: RGBAColor
    public var baseWidth: Double
    public var points: [StrokePoint]

    /// Creates a stroke.
    public init(
        id: UUID = UUID(), color: RGBAColor, baseWidth: Double, points: [StrokePoint] = []
    ) {
        self.id = id
        self.color = color
        self.baseWidth = baseWidth
        self.points = points
    }

    /// Bounding box of the point positions (ignores width); nil when there are no points.
    public var bounds: Bounds? {
        guard let first = points.first?.position else { return nil }
        var lo = first
        var hi = first
        for p in points {
            lo = Vec2(Swift.min(lo.x, p.position.x), Swift.min(lo.y, p.position.y))
            hi = Vec2(Swift.max(hi.x, p.position.x), Swift.max(hi.y, p.position.y))
        }
        return Bounds(min: lo, max: hi)
    }
}
