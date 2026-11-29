// CONTRACT FILE — shared by every module. Change only via an issue that is explicitly about contracts.

import Foundation

/// 8-bit single-channel image, row-major, tightly packed (`pixels.count == width * height`).
public struct LumaImage: Sendable, Equatable {
    public let width: Int
    public let height: Int
    public var pixels: [UInt8]

    public init(width: Int, height: Int, pixels: [UInt8]) {
        precondition(pixels.count == width * height, "LumaImage pixel count mismatch")
        self.width = width
        self.height = height
        self.pixels = pixels
    }

    public init(width: Int, height: Int, fill: UInt8 = 0) {
        self.init(width: width, height: height, pixels: [UInt8](repeating: fill, count: width * height))
    }

    public var size: Vec2 { Vec2(Double(width), Double(height)) }

    /// Unchecked-ish access; caller keeps x/y in bounds.
    @inlinable public subscript(x: Int, y: Int) -> UInt8 {
        get { pixels[y * width + x] }
        set { pixels[y * width + x] = newValue }
    }

    /// Bilinear sample at a pixel-space position (pixel centers at integer + 0.5). Clamps to the border.
    public func sample(atPixel p: Vec2) -> Double {
        let fx = min(max(p.x - 0.5, 0), Double(width - 1))
        let fy = min(max(p.y - 0.5, 0), Double(height - 1))
        let x0 = Int(fx), y0 = Int(fy)
        let x1 = min(x0 + 1, width - 1), y1 = min(y0 + 1, height - 1)
        let tx = fx - Double(x0), ty = fy - Double(y0)
        let a = Double(self[x0, y0]), b = Double(self[x1, y0])
        let c = Double(self[x0, y1]), d = Double(self[x1, y1])
        return (a * (1 - tx) + b * tx) * (1 - ty) + (c * (1 - tx) + d * tx) * ty
    }

    /// Bilinear sample at an image-space (normalized) position.
    public func sample(atNormalized p: Vec2) -> Double {
        sample(atPixel: Vec2(p.x * Double(width), p.y * Double(height)))
    }
}

/// 8-bit BGRA image, row-major, tightly packed (`pixels.count == width * height * 4`).
/// This is the analysis-resolution copy of a camera frame (the capture layer downsamples, e.g. to 960×720).
public struct BGRAImage: Sendable, Equatable {
    public let width: Int
    public let height: Int
    public var pixels: [UInt8]

    public init(width: Int, height: Int, pixels: [UInt8]) {
        precondition(pixels.count == width * height * 4, "BGRAImage pixel count mismatch")
        self.width = width
        self.height = height
        self.pixels = pixels
    }

    public var size: Vec2 { Vec2(Double(width), Double(height)) }

    /// (r, g, b) in 0...255.
    @inlinable public func rgb(x: Int, y: Int) -> (r: UInt8, g: UInt8, b: UInt8) {
        let i = (y * width + x) * 4
        return (pixels[i + 2], pixels[i + 1], pixels[i])
    }

    /// Rec. 601 luma conversion.
    public func luma() -> LumaImage {
        let count = width * height
        var out = [UInt8](repeating: 0, count: count)
        pixels.withUnsafeBufferPointer { srcBuffer in
            out.withUnsafeMutableBufferPointer { dstBuffer in
                guard let src = srcBuffer.baseAddress, let dst = dstBuffer.baseAddress else { return }
                // Unchecked arithmetic is exact here: the weighted sum is at most 255 * 256.
                var s = src
                for i in 0..<count {
                    let b = Int(s[0])
                    let g = Int(s[1])
                    let r = Int(s[2])
                    let sum: Int = r &* 77 &+ g &* 150 &+ b &* 29
                    dst[i] = UInt8(truncatingIfNeeded: sum &>> 8)
                    s += 4
                }
            }
        }
        return LumaImage(width: width, height: height, pixels: out)
    }
}
