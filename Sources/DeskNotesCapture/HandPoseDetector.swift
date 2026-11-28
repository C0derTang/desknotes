import CoreGraphics
import CoreVideo
import DeskNotesCore
import Foundation
import Vision

import enum DeskNotesCore.Chirality

/// Runs Vision hand-pose detection and converts results to Core's `HandObservation` (image space, top-left).
public final class HandPoseDetector: @unchecked Sendable {
    public let maxHands: Int
    /// How `detect(in: BGRAImage)` pads and orients the analysis image before Vision sees it.
    public let preparation: VisionInputPreparation
    private let lock = NSLock()
    private let request = VNDetectHumanHandPoseRequest()
    private let sequenceHandler = VNSequenceRequestHandler()
    /// Reused padded canvas (guarded by `lock`); its padding is painted once, only the frame region is rewritten.
    private var canvas: CVPixelBuffer?
    private var canvasGeometry: VisionInputGeometry?

    /// Neutral desk-like fill of the padding, BGRA (≈ RGB 128, 115, 102).
    static let paddingFill: (b: UInt8, g: UInt8, r: UInt8) = (102, 115, 128)

    /// Creates a detector that reuses one Vision request and sequence handler across calls (thread-safe).
    public init(maxHands: Int = 2, preparation: VisionInputPreparation = .init()) {
        self.maxHands = maxHands
        self.preparation = preparation
        request.maximumHandCount = maxHands
    }

    /// The hand-pose path: pads the analysis-resolution `image` per `preparation`, runs Vision with the matching
    /// orientation and maps every joint back to image space of `image` (top-left). Joints in the padding are kept,
    /// so locations may fall outside [0, 1].
    public func detect(in image: BGRAImage) throws -> [HandObservation] {
        try lock.withLock {
            let geometry = VisionInputGeometry(
                imageWidth: image.width, imageHeight: image.height, preparation: preparation)
            let buffer = try preparedCanvas(for: image, geometry: geometry)
            try sequenceHandler.perform([request], on: buffer, orientation: geometry.orientation)
            return collect(geometry)
        }
    }

    /// Runs VNDetectHumanHandPoseRequest on the unpadded buffer. Returns observations in IMAGE SPACE (top-left).
    public func detect(in pixelBuffer: CVPixelBuffer) throws -> [HandObservation] {
        try lock.withLock {
            try sequenceHandler.perform([request], on: pixelBuffer)
            return collect(.identity)
        }
    }

    /// Same as `detect(in: CVPixelBuffer)` for a `CGImage` (unpadded).
    public func detect(in cgImage: CGImage) throws -> [HandObservation] {
        try lock.withLock {
            try sequenceHandler.perform([request], on: cgImage)
            return collect(.identity)
        }
    }

    private func collect(_ geometry: VisionInputGeometry) -> [HandObservation] {
        (request.results ?? []).compactMap { Self.observation(from: $0, geometry: geometry) }
    }

    /// Copies `image` into the reused padded canvas (created and padding-filled when the geometry changes).
    private func preparedCanvas(for image: BGRAImage, geometry: VisionInputGeometry) throws -> CVPixelBuffer {
        if canvas == nil || canvasGeometry != geometry {
            canvas = try Self.makeCanvas(geometry)
            canvasGeometry = geometry
        }
        let buffer = canvas!
        guard CVPixelBufferLockBaseAddress(buffer, []) == kCVReturnSuccess,
            let base = CVPixelBufferGetBaseAddress(buffer)
        else { throw HandPoseDetectorError.canvasUnavailable }
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        Self.blit(image, into: base, stride: CVPixelBufferGetBytesPerRow(buffer), geometry: geometry)
        return buffer
    }

    /// Writes `image` row by row into a canvas at `geometry`'s frame position (top rows, `padLeft` pixels in).
    static func blit(_ image: BGRAImage, into base: UnsafeMutableRawPointer, stride: Int, geometry: VisionInputGeometry)
    {
        let rowBytes = image.width * 4
        let offset = geometry.padLeft * 4
        image.pixels.withUnsafeBytes { src in
            guard let srcBase = src.baseAddress else { return }
            for y in 0..<image.height {
                memcpy(base + y * stride + offset, srcBase + y * rowBytes, rowBytes)
            }
        }
    }

    /// Allocates an IOSurface-backed BGRA canvas of the padded size, entirely filled with `paddingFill`.
    static func makeCanvas(_ geometry: VisionInputGeometry) throws -> CVPixelBuffer {
        var out: CVPixelBuffer?
        let attributes: [String: Any] = [kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any]()]
        let status = CVPixelBufferCreate(
            nil, geometry.paddedWidth, geometry.paddedHeight, kCVPixelFormatType_32BGRA, attributes as CFDictionary,
            &out)
        guard status == kCVReturnSuccess, let buffer = out,
            CVPixelBufferLockBaseAddress(buffer, []) == kCVReturnSuccess,
            let base = CVPixelBufferGetBaseAddress(buffer)
        else { throw HandPoseDetectorError.canvasUnavailable }
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        let fill = paddingFill
        var pattern = UInt32(fill.b) | UInt32(fill.g) << 8 | UInt32(fill.r) << 16 | UInt32(255) << 24
        memset_pattern4(base, &pattern, CVPixelBufferGetBytesPerRow(buffer) * geometry.paddedHeight)
        return buffer
    }

    // MARK: - Pure mappings

    /// Vision point (normalized, bottom-left origin) → image space (top-left origin). The only y flip in the app.
    public static func imagePoint(fromVision x: Double, _ y: Double) -> Vec2 {
        Vec2(x, 1 - y)
    }

    /// Maps a Vision joint name to `HandJoint` (nil for unknown names).
    public static func joint(from name: VNHumanHandPoseObservation.JointName) -> HandJoint? {
        switch name {
        case .wrist: .wrist
        case .thumbCMC: .thumbCMC
        case .thumbMP: .thumbMP
        case .thumbIP: .thumbIP
        case .thumbTip: .thumbTip
        case .indexMCP: .indexMCP
        case .indexPIP: .indexPIP
        case .indexDIP: .indexDIP
        case .indexTip: .indexTip
        case .middleMCP: .middleMCP
        case .middlePIP: .middlePIP
        case .middleDIP: .middleDIP
        case .middleTip: .middleTip
        case .ringMCP: .ringMCP
        case .ringPIP: .ringPIP
        case .ringDIP: .ringDIP
        case .ringTip: .ringTip
        case .littleMCP: .littleMCP
        case .littlePIP: .littlePIP
        case .littleDIP: .littleDIP
        case .littleTip: .littleTip
        default: nil
        }
    }

    /// Maps Vision chirality to Core chirality.
    public static func chirality(from c: VNChirality) -> Chirality {
        switch c {
        case .left: .left
        case .right: .right
        default: .unknown
        }
    }

    /// Converts one Vision observation, mapping every joint through `geometry` (no clamping, no dropping).
    static func observation(from vn: VNHumanHandPoseObservation, geometry: VisionInputGeometry = .identity)
        -> HandObservation?
    {
        guard let points = try? vn.recognizedPoints(.all) else { return nil }
        var joints: [HandJoint: JointPoint] = [:]
        for (name, p) in points {
            guard let joint = joint(from: name) else { continue }
            joints[joint] = JointPoint(
                location: geometry.imagePoint(fromVision: Double(p.location.x), Double(p.location.y)),
                confidence: p.confidence)
        }
        guard !joints.isEmpty else { return nil }
        return HandObservation(chirality: chirality(from: vn.chirality), joints: joints, confidence: vn.confidence)
    }
}

/// Errors from `HandPoseDetector`.
public enum HandPoseDetectorError: Error {
    /// The padded Vision canvas could not be allocated or locked.
    case canvasUnavailable
}
