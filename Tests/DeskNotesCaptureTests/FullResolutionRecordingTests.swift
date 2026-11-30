import CoreVideo
import DeskNotesCore
import Foundation
import ImageIO
import Testing

@testable import DeskNotesCapture

/// A desk-like 1920x1440 frame: smooth gradient, mild seeded noise and a few thin dark strokes.
private func deskLikeFrame(width: Int = 1920, height: Int = 1440) -> BGRAImage {
    var px = [UInt8](repeating: 255, count: width * height * 4)
    var state: UInt64 = 12345
    for y in 0..<height {
        for x in 0..<width {
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            let noise = Int((state >> 60) & 7) - 4
            let base = 150 + (x * 60 / width) + (y * 40 / height)
            let i = (y * width + x) * 4
            let v = UInt8(clamping: base + noise)
            px[i] = v
            px[i + 1] = UInt8(clamping: Int(v) + 4)
            px[i + 2] = UInt8(clamping: Int(v) + 8)
        }
    }
    for t in 0..<(width / 5) {
        let x = width / 5 + t * 2
        let y = height / 3 + Int(60 * sin(Double(t) / 25))
        for dy in -1...1 {
            for dx in -1...1 {
                let i = ((y + dy) * width + x + dx) * 4
                px[i] = 30
                px[i + 1] = 30
                px[i + 2] = 40
            }
        }
    }
    return BGRAImage(width: width, height: height, pixels: px)
}

/// A 32BGRA camera-style buffer holding `image` (the live path's input).
private func pixelBuffer(_ image: BGRAImage) throws -> CVPixelBuffer {
    var buffer: CVPixelBuffer?
    CVPixelBufferCreate(nil, image.width, image.height, kCVPixelFormatType_32BGRA, nil, &buffer)
    let pb = try #require(buffer)
    CVPixelBufferLockBaseAddress(pb, [])
    defer { CVPixelBufferUnlockBaseAddress(pb, []) }
    let base = try #require(CVPixelBufferGetBaseAddress(pb))
    let stride = CVPixelBufferGetBytesPerRow(pb)
    image.pixels.withUnsafeBytes { src in
        for y in 0..<image.height {
            memcpy(base + y * stride, src.baseAddress! + y * image.width * 4, image.width * 4)
        }
    }
    return pb
}

private func tempDirectory() -> URL {
    FileManager.default.temporaryDirectory.appendingPathComponent("desknotes-fullres-\(UUID().uuidString)")
}

private func meanAbsoluteError(_ a: BGRAImage, _ b: BGRAImage) -> (mean: Double, max: Int) {
    var sum = 0
    var worst = 0
    for i in 0..<a.pixels.count where i % 4 != 3 {
        let d = abs(Int(a.pixels[i]) - Int(b.pixels[i]))
        sum += d
        worst = max(worst, d)
    }
    return (Double(sum) / Double(a.pixels.count / 4 * 3), worst)
}

@Suite struct FullResolutionRecordingTests {
    /// Bound on the replayed analysis image vs the live conversion: mean abs error per channel (JPEG q 0.8 on a
    /// textured frame, then a 2x box-like downscale which averages most of it away).
    static let meanErrorBound = 2.0

    @Test func downscaleMatchesLiveConversionExactly() throws {
        let full = deskLikeFrame()
        let live = try #require(PixelBufferConversion.bgraImage(from: try pixelBuffer(full), width: 960))
        let replay = try #require(PixelBufferConversion.downscale(full, width: 960))
        #expect(live.width == 960 && live.height == 720)
        #expect(replay == live)
    }

    @Test func fullResolutionRoundTripMatchesLiveWithinJPEGError() throws {
        let dir = tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let full = deskLikeFrame()
        let live = try #require(PixelBufferConversion.bgraImage(from: try pixelBuffer(full), width: 960))
        let hand = HandObservation(
            chirality: .right, joints: [.indexTip: JointPoint(location: Vec2(0.4, 0.2), confidence: 0.5)],
            confidence: 0.8)
        let rec = try FrameRecorder(directory: dir, jpegQuality: 0.8)
        for i in 0..<2 {
            let frame = FrameInput(timestamp: 5 + Double(i) / 30, image: live, hands: i == 1 ? [hand] : [])
            try rec.append(frame, fullResolution: full)
        }
        try rec.finish()

        let reader = try RecordingReader(directory: dir)
        let expectedInfo = RecordingInfo(frameWidth: 1920, frameHeight: 1440, analysisWidth: 960, analysisHeight: 720)
        #expect(reader.info == expectedInfo)
        let frames = Array(reader)
        #expect(frames.count == 2)
        #expect(frames[1].hands == [hand])
        #expect(frames[0].image.width == 960 && frames[0].image.height == 720)
        let err = meanAbsoluteError(frames[0].image, live)
        print("full-res round trip vs live conversion: mean abs error \(err.mean), max \(err.max)")
        #expect(err.mean < Self.meanErrorBound)
    }

    @Test func oldFormatRecordingReplaysUnchanged() throws {
        let dir = tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let image = deskLikeFrame(width: 960, height: 720)
        let rec = try FrameRecorder(directory: dir)
        try rec.append(FrameInput(timestamp: 1, image: image, hands: []))
        try rec.finish()
        // Recordings made before `recording.json` existed have no such file.
        try FileManager.default.removeItem(at: dir.appendingPathComponent("recording.json"))

        let reader = try RecordingReader(directory: dir)
        #expect(reader.info == nil)
        let frame = try #require(Array(reader).first)
        let jpeg = dir.appendingPathComponent("frames/000001.jpg")
        let src = try #require(CGImageSourceCreateWithURL(jpeg as CFURL, nil))
        let cg = try #require(CGImageSourceCreateImageAtIndex(src, 0, nil))
        let direct = try #require(PixelBufferConversion.bgraImage(from: cg, width: nil))
        #expect(frame.image == direct)
    }

    @Test func analysisSizeRecordingWritesMatchingInfo() throws {
        let dir = tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let rec = try FrameRecorder(directory: dir)
        try rec.append(FrameInput(timestamp: 1, image: deskLikeFrame(width: 96, height: 72), hands: []))
        try rec.finish()
        let reader = try RecordingReader(directory: dir)
        let expectedInfo = RecordingInfo(frameWidth: 96, frameHeight: 72, analysisWidth: 96, analysisHeight: 72)
        #expect(reader.info == expectedInfo)
        #expect(Array(reader).first?.image.width == 96)
    }

    /// Prints ms per 1920x1440 frame for each JPEG quality (no pass/fail on speed: CI machines vary).
    @Test func encodeThroughputReport() throws {
        let full = deskLikeFrame()
        let analysis = try #require(PixelBufferConversion.downscale(full, width: 960))
        let buffer = try pixelBuffer(full)
        var start = DispatchTime.now().uptimeNanoseconds
        for _ in 0..<20 { _ = PixelBufferConversion.copyBGRA(buffer) }
        let copyMs = Double(DispatchTime.now().uptimeNanoseconds - start) / 1e6 / 20
        start = DispatchTime.now().uptimeNanoseconds
        for _ in 0..<20 { _ = PixelBufferConversion.bgraImage(from: buffer, width: 960) }
        let analysisMs = Double(DispatchTime.now().uptimeNanoseconds - start) / 1e6 / 20
        print(
            String(
                format: "capture queue: native copy %.2f ms/frame, analysis downscale %.2f ms/frame", copyMs, analysisMs
            ))
        for quality in [0.9, 0.8, 0.7] {
            let dir = tempDirectory()
            defer { try? FileManager.default.removeItem(at: dir) }
            let rec = try FrameRecorder(directory: dir, jpegQuality: quality)
            let frames = 12
            start = DispatchTime.now().uptimeNanoseconds
            for i in 0..<frames {
                try rec.append(FrameInput(timestamp: Double(i), image: analysis, hands: []), fullResolution: full)
            }
            let ms = Double(DispatchTime.now().uptimeNanoseconds - start) / 1e6 / Double(frames)
            let size =
                try FileManager.default.attributesOfItem(
                    atPath: dir.appendingPathComponent("frames/000001.jpg").path)[.size] as? Int ?? 0
            try rec.finish()
            print("encode 1920x1440 q\(quality): \(String(format: "%.1f", ms)) ms/frame, \(size / 1024) KB/frame")
        }
    }
}
