import AVFoundation
import DeskNotesCore
import Foundation
import Testing
import Vision

@testable import DeskNotesCapture

private func gradientImage(width: Int, height: Int) -> BGRAImage {
    var px = [UInt8](repeating: 255, count: width * height * 4)
    for y in 0..<height {
        for x in 0..<width {
            let i = (y * width + x) * 4
            px[i] = UInt8(x * 255 / max(1, width - 1))
            px[i + 1] = UInt8(y * 255 / max(1, height - 1))
            px[i + 2] = 128
        }
    }
    return BGRAImage(width: width, height: height, pixels: px)
}

@Suite struct ConversionTests {
    @Test func cgImageRoundTripIsLossless() throws {
        let img = gradientImage(width: 64, height: 48)
        let cg = try #require(PixelBufferConversion.cgImage(from: img))
        let back = try #require(PixelBufferConversion.bgraImage(from: cg, width: nil))
        #expect(back.width == 64 && back.height == 48)
        #expect(back == img)
    }

    @Test func cgImageResizeKeepsAspect() throws {
        let cg = try #require(PixelBufferConversion.cgImage(from: gradientImage(width: 64, height: 48)))
        let small = try #require(PixelBufferConversion.bgraImage(from: cg, width: 32))
        #expect(small.width == 32 && small.height == 24)
    }

    @Test func pixelBufferDownscale() throws {
        let src = gradientImage(width: 128, height: 96)
        var pb: CVPixelBuffer?
        CVPixelBufferCreate(nil, 128, 96, kCVPixelFormatType_32BGRA, nil, &pb)
        let buffer = try #require(pb)
        CVPixelBufferLockBaseAddress(buffer, [])
        let base = CVPixelBufferGetBaseAddress(buffer)!.assumingMemoryBound(to: UInt8.self)
        let stride = CVPixelBufferGetBytesPerRow(buffer)
        for y in 0..<96 {
            _ = src.pixels.withUnsafeBufferPointer { memcpy(base + y * stride, $0.baseAddress! + y * 512, 512) }
        }
        CVPixelBufferUnlockBaseAddress(buffer, [])

        let out = try #require(PixelBufferConversion.bgraImage(from: buffer, width: 64))
        #expect(out.width == 64 && out.height == 48)
        // Center pixel of the gradient should be ~mid-grey in blue/green.
        let i = (24 * 64 + 32) * 4
        #expect(abs(Int(out.pixels[i]) - 128) < 8)
        #expect(abs(Int(out.pixels[i + 1]) - 128) < 8)
        #expect(abs(Int(out.pixels[i + 2]) - 128) < 3)
        // Green ramps top to bottom: a vertical flip would invert these.
        let top = (2 * 64 + 32) * 4 + 1
        let bottom = (45 * 64 + 32) * 4 + 1
        #expect(out.pixels[top] < 40)
        #expect(out.pixels[bottom] > 215)
    }
}

@Suite struct HandMappingTests {
    @Test func yIsFlipped() {
        let p = HandPoseDetector.imagePoint(fromVision: 0.25, 0.9)
        #expect(abs(p.x - 0.25) < 1e-12)
        #expect(abs(p.y - 0.1) < 1e-12)
    }

    @Test func everyHandJointIsMappedOnce() {
        let names: [VNHumanHandPoseObservation.JointName] = [
            .wrist, .thumbCMC, .thumbMP, .thumbIP, .thumbTip, .indexMCP, .indexPIP, .indexDIP, .indexTip,
            .middleMCP, .middlePIP, .middleDIP, .middleTip, .ringMCP, .ringPIP, .ringDIP, .ringTip,
            .littleMCP, .littlePIP, .littleDIP, .littleTip,
        ]
        let mapped = names.compactMap(HandPoseDetector.joint(from:))
        #expect(Set(mapped) == Set(HandJoint.allCases))
        #expect(mapped.count == 21)
    }

    @Test func chiralityMapping() {
        #expect(HandPoseDetector.chirality(from: .left) == .left)
        #expect(HandPoseDetector.chirality(from: .right) == .right)
        #expect(HandPoseDetector.chirality(from: .unknown) == .unknown)
    }

    @Test func blankImageHasNoHands() throws {
        let cg = try #require(PixelBufferConversion.cgImage(from: gradientImage(width: 128, height: 96)))
        #expect(try HandPoseDetector().detect(in: cg).isEmpty)
    }
}

@Suite struct RecorderTests {
    @Test func roundTrip() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("desknotes-rec-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let hand = HandObservation(
            chirality: .right,
            joints: [
                .wrist: JointPoint(location: Vec2(0.5, 0.75), confidence: 0.9),
                .indexTip: JointPoint(location: Vec2(0.4, 0.2), confidence: 0.5),
            ], confidence: 0.8)
        let rec = try FrameRecorder(directory: dir)
        for i in 0..<3 {
            try rec.append(
                FrameInput(
                    timestamp: 10 + Double(i) / 30, image: gradientImage(width: 64, height: 48),
                    hands: i == 1 ? [hand] : []))
        }
        try rec.finish()

        let reader = try RecordingReader(directory: dir)
        let frames = Array(reader)
        #expect(frames.count == 3)
        let expectedTimestamp: TimeInterval = 10 + 2.0 / 30
        #expect(abs(frames[2].timestamp - expectedTimestamp) < 1e-9)
        #expect(frames[1].hands == [hand])
        #expect(frames[0].hands.isEmpty)
        #expect(frames[0].image.width == 64 && frames[0].image.height == 48)
        // JPEG is lossy: compare mean absolute error.
        let ref = gradientImage(width: 64, height: 48)
        var err = 0
        for i in 0..<ref.pixels.count { err += abs(Int(ref.pixels[i]) - Int(frames[0].image.pixels[i])) }
        #expect(Double(err) / Double(ref.pixels.count) < 6)
    }
}

private let cameraUsable =
    CameraDiscovery.authorizationStatus() == .authorized && !CameraDiscovery.availableCameras().isEmpty

@Suite struct LiveCameraTests {
    @Test(.enabled(if: cameraUsable)) func liveFramesArrive() async throws {
        var config = DeskCameraSession.Configuration()
        config.detectHands = true
        let session = DeskCameraSession(configuration: config)
        let box = FrameBox()
        session.onFrame = { box.add($0) }
        try session.start(cameraID: nil)
        defer { session.stop() }
        for _ in 0..<40 where box.count < 5 { try await Task.sleep(nanoseconds: 100_000_000) }
        let frame = try #require(box.first)
        #expect(frame.image.width == 960)
        #expect(frame.luma.width == 960)
        if CameraDiscovery.availableCameras().first?.isDeskView == true {
            #expect(frame.image.height == 720)
        }
        #expect(box.count >= 3)
    }
}

private final class FrameBox: @unchecked Sendable {
    private let lock = NSLock()
    private var frames: [FrameInput] = []
    func add(_ f: FrameInput) { lock.lock(); frames.append(f); lock.unlock() }
    var count: Int { lock.lock(); defer { lock.unlock() }; return frames.count }
    var first: FrameInput? { lock.lock(); defer { lock.unlock() }; return frames.first }
}
