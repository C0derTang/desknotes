import Foundation

/// Slowly-updated model of the empty desk (3×3 box-filtered luma), used to tell *new* ink from desk texture,
/// old ink and lighting.
///
/// Only ROI pixels that are not covered by the pen/hand, not in the predicted pen shadow and not near recent tip
/// positions are updated, so the model shows the desk as it looked just before the pen got there. Unknown pixels
/// (never observed) hold a negative value. Storage is allocated once per image size.
struct BackgroundModel: Sendable {
    /// Exponential update rate per frame for observed desk pixels.
    static let rate: Float = 0.12

    private(set) var width = 0
    private(set) var height = 0
    private(set) var values: [Float] = []

    /// Forgets the model.
    mutating func reset() {
        width = 0
        height = 0
        values = []
    }

    /// Background value at an integer pixel, nil when unknown or outside the image.
    @inline(__always) func value(x: Int, y: Int) -> Float? {
        guard x >= 0, y >= 0, x < width, y < height else { return nil }
        let v = values[y * width + x]
        return v >= 0 ? v : nil
    }

    /// Blends the smoothed ROI into the model wherever `mask` has none of `blockingBits` set.
    mutating func update(
        _ smoothed: SmoothedROI, mask: RegionMask, imageWidth: Int, imageHeight: Int, blockingBits: UInt8
    ) {
        if width != imageWidth || height != imageHeight {
            width = imageWidth
            height = imageHeight
            values = [Float](repeating: -1, count: imageWidth * imageHeight)
        }
        let rect = smoothed.rect
        guard rect == mask.rect, !rect.isEmpty else { return }
        let rw = rect.width
        let fullWidth = width
        let rate = Self.rate
        smoothed.values.withUnsafeBufferPointer { src in
            mask.bits.withUnsafeBufferPointer { bits in
                values.withUnsafeMutableBufferPointer { dst in
                    for ly in 0..<rect.height {
                        let row = (rect.y0 + ly) * fullWidth + rect.x0
                        for lx in 0..<rw {
                            let li = ly * rw + lx
                            if bits[li] & blockingBits != 0 { continue }
                            let s = src[li]
                            let old = dst[row + lx]
                            dst[row + lx] = old < 0 ? s : old + (s - old) * rate
                        }
                    }
                }
            }
        }
    }
}
