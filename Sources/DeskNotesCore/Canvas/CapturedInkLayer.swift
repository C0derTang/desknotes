import Foundation

/// One rectangle of the captured-ink raster (desk space), as reported by `InkCapture`.
public struct CapturedInkTile: Sendable, Equatable {
    /// Top-left corner in raster pixels.
    public var x: Int
    public var y: Int
    public var width: Int
    public var height: Int
    /// Ink opacity per pixel (0 = no ink), row-major, `width * height` values.
    public var alpha: [UInt8]

    /// Creates a tile.
    public init(x: Int, y: Int, width: Int, height: Int, alpha: [UInt8]) {
        precondition(alpha.count == width * height, "CapturedInkTile alpha count mismatch")
        self.x = x
        self.y = y
        self.width = width
        self.height = height
        self.alpha = alpha
    }
}

/// What ink capture changed on one frame.
public struct CapturedInkUpdate: Sendable, Equatable {
    /// Size of the desk-space raster the tiles belong to (desk space [0, 1]² spans it).
    public var rasterWidth: Int
    public var rasterHeight: Int
    /// Tiles whose ink changed this frame (their full current contents).
    public var tiles: [CapturedInkTile]
    /// Newly captured ink pixels credited to tracked strokes, keyed by the engine's stroke ordinal (0 = the first
    /// stroke the engine began). Ink found where the pen went while not inking is not credited.
    public var strokeCredits: [Int: Int]

    /// Creates an update.
    public init(rasterWidth: Int, rasterHeight: Int, tiles: [CapturedInkTile] = [], strokeCredits: [Int: Int] = [:]) {
        self.rasterWidth = rasterWidth
        self.rasterHeight = rasterHeight
        self.tiles = tiles
        self.strokeCredits = strokeCredits
    }
}

/// The ink the camera saw on the paper, as a desk-space raster: canvas content that replaces the tracked strokes
/// once revealed. Desk space [0, 1]² spans the raster and is placed on the canvas at `canvasRect`.
public struct CapturedInkLayer: Sendable, Equatable {
    public private(set) var width: Int
    public private(set) var height: Int
    /// Ink opacity per raster pixel, row-major.
    public private(set) var alpha: [UInt8]
    /// Ink color.
    public var color: RGBAColor
    /// Canvas-space rectangle desk space [0, 1]² maps onto (top-left, bottom-right).
    public var canvasMin: Vec2
    public var canvasMax: Vec2

    /// Creates an empty layer.
    public init(width: Int = 0, height: Int = 0, color: RGBAColor = .black, canvasMin: Vec2, canvasMax: Vec2) {
        self.width = max(width, 0)
        self.height = max(height, 0)
        self.alpha = [UInt8](repeating: 0, count: self.width * self.height)
        self.color = color
        self.canvasMin = canvasMin
        self.canvasMax = canvasMax
    }

    /// Creates a layer from its pixels (`alpha` must hold `width * height` values; otherwise the layer is empty).
    public init(width: Int, height: Int, alpha: [UInt8], color: RGBAColor, canvasMin: Vec2, canvasMax: Vec2) {
        self.init(width: width, height: height, color: color, canvasMin: canvasMin, canvasMax: canvasMax)
        if alpha.count == self.alpha.count { self.alpha = alpha }
    }

    /// Premultiplied RGBA bytes of the raster in the layer's color (row-major, top row first), for image rendering.
    public func premultipliedRGBA() -> [UInt8] {
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        let c = color
        for i in 0..<(width * height) where alpha[i] > 0 {
            let a = Double(alpha[i]) / 255 * c.a
            bytes[i * 4] = UInt8((c.r * a * 255).rounded())
            bytes[i * 4 + 1] = UInt8((c.g * a * 255).rounded())
            bytes[i * 4 + 2] = UInt8((c.b * a * 255).rounded())
            bytes[i * 4 + 3] = UInt8((a * 255).rounded())
        }
        return bytes
    }

    /// Copy moved by `delta` on the canvas.
    public func translated(by delta: Vec2) -> CapturedInkLayer {
        var copy = self
        copy.canvasMin += delta
        copy.canvasMax += delta
        return copy
    }

    /// Number of raster pixels with ink.
    public var inkPixelCount: Int { alpha.reduce(0) { $0 + ($1 > 0 ? 1 : 0) } }

    /// Copies the update's tiles in (re-allocating, empty, when the raster size changed).
    public mutating func apply(_ update: CapturedInkUpdate) {
        if update.rasterWidth != width || update.rasterHeight != height {
            width = max(update.rasterWidth, 0)
            height = max(update.rasterHeight, 0)
            alpha = [UInt8](repeating: 0, count: width * height)
        }
        for tile in update.tiles {
            for ty in 0..<tile.height {
                let y = tile.y + ty
                guard y >= 0, y < height else { continue }
                for tx in 0..<tile.width {
                    let x = tile.x + tx
                    guard x >= 0, x < width else { continue }
                    alpha[y * width + x] = tile.alpha[ty * tile.width + tx]
                }
            }
        }
    }

    /// Canvas-space size of one raster pixel.
    public var pixelSize: Vec2 {
        guard width > 0, height > 0 else { return .zero }
        let span = canvasMax - canvasMin
        return Vec2(span.x / Double(width), span.y / Double(height))
    }

    /// Canvas-space position of the top-left corner of raster pixel (x, y).
    public func canvasPoint(x: Int, y: Int) -> Vec2 {
        canvasMin + Vec2(Double(x), Double(y)) * pixelSize
    }
}
