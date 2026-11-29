import Foundation

/// Slowly-updated model of the empty desk (3×3 box-filtered luma), used to tell *new* ink from desk texture,
/// old ink and lighting.
///
/// Only ROI pixels that are not covered by the pen/hand, not in the predicted pen shadow and not near recent tip
/// positions are updated, so the model shows the desk as it looked just before the pen got there. Each pixel also
/// remembers the frame it was last updated: a value older than `maxAge` frames (the ROI moved away, or the hand
/// covered it) is stale — the desk may have changed (ink drawn, lighting) — and is not trusted. Unknown pixels
/// (never observed) hold a negative value. Storage is allocated once per image size.
struct BackgroundModel: Sendable {
    /// Exponential update rate per frame for observed desk pixels.
    static let rate: Float = 0.12
    /// Frames after which a background value is stale.
    static let maxAge: Int32 = 45

    /// What the model knows about one pixel.
    enum Sample: Equatable {
        /// Never observed.
        case unknown
        /// Observed, but not within `maxAge` frames.
        case stale
        /// Recently observed desk value.
        case fresh(Float)
    }

    private(set) var width = 0
    private(set) var height = 0
    private(set) var values: [Float] = []
    private var stamps: [Int32] = []

    /// Forgets the model.
    mutating func reset() {
        width = 0
        height = 0
        values = []
        stamps = []
    }

    /// Background value at an integer pixel, nil when unknown or outside the image (regardless of age).
    @inline(__always) func value(x: Int, y: Int) -> Float? {
        guard x >= 0, y >= 0, x < width, y < height else { return nil }
        let v = values[y * width + x]
        return v >= 0 ? v : nil
    }

    /// Background knowledge at an integer pixel on frame `frame`.
    @inline(__always) func sample(x: Int, y: Int, frame: Int) -> Sample {
        guard x >= 0, y >= 0, x < width, y < height else { return .unknown }
        let i = y * width + x
        let v = values[i]
        guard v >= 0 else { return .unknown }
        return Int32(truncatingIfNeeded: frame) - stamps[i] > Self.maxAge ? .stale : .fresh(v)
    }

    /// Blends the smoothed ROI into the model wherever `mask` has none of `blockingBits` set, stamping `frame`.
    mutating func update(
        _ smoothed: SmoothedROI, mask: RegionMask, imageWidth: Int, imageHeight: Int, blockingBits: UInt8, frame: Int
    ) {
        if width != imageWidth || height != imageHeight {
            width = imageWidth
            height = imageHeight
            values = [Float](repeating: -1, count: imageWidth * imageHeight)
            stamps = [Int32](repeating: 0, count: imageWidth * imageHeight)
        }
        let rect = smoothed.rect
        guard rect == mask.rect, !rect.isEmpty else { return }
        let rw = rect.width
        let fullWidth = width
        let rate = Self.rate
        let now = Int32(truncatingIfNeeded: frame)
        let maxAge = Self.maxAge
        smoothed.values.withUnsafeBufferPointer { src in
            mask.bits.withUnsafeBufferPointer { bits in
                stamps.withUnsafeMutableBufferPointer { st in
                    values.withUnsafeMutableBufferPointer { dst in
                        // Straight-line per pixel (a blocked pixel keeps its value and stamp), with wrapping index
                        // arithmetic on indices inside the ROI and the image, so the loop vectorizes.
                        for ly in 0..<rect.height {
                            let row = (rect.y0 &+ ly) &* fullWidth &+ rect.x0
                            let local = ly &* rw
                            for lx in 0..<rw {
                                let li = local &+ lx
                                let gi = row &+ lx
                                let blocked = bits[li] & blockingBits != 0
                                let s = src[li]
                                let old = dst[gi]
                                let stamp = st[gi]
                                // Unknown or stale: restart from the current value instead of blending.
                                let restart = old < 0 || now &- stamp > maxAge
                                let blended = restart ? s : old + (s - old) * rate
                                dst[gi] = blocked ? old : blended
                                st[gi] = blocked ? stamp : now
                            }
                        }
                    }
                }
            }
        }
    }
}
