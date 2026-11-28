import CoreVideo
import DeskNotesCore
import Foundation
import Testing

@testable import DeskNotesCapture

private let latencyCameraUsable =
    CameraDiscovery.authorizationStatus() == .authorized && !CameraDiscovery.availableCameras().isEmpty

private final class TimedBox: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [(FrameInput, CaptureTiming)] = []
    func add(_ f: FrameInput, _ t: CaptureTiming) { lock.withLock { items.append((f, t)) } }
    var count: Int { lock.withLock { items.count } }
    var first: (FrameInput, CaptureTiming)? { lock.withLock { items.first } }
}

@Suite struct CaptureLatencyTests {
    @Test func timingTotalIsSum() {
        let t = CaptureTiming(cameraDelay: 0.06, processing: 0.005)
        let expected = 0.065
        #expect(abs(t.total - expected) < 1e-9)
    }

    @Test func bgraCopyHonorsRowStride() throws {
        var buffer: CVPixelBuffer?
        let status = CVPixelBufferCreate(nil, 5, 3, kCVPixelFormatType_32BGRA, nil, &buffer)
        #expect(status == kCVReturnSuccess)
        let pb = try #require(buffer)
        CVPixelBufferLockBaseAddress(pb, [])
        let base = try #require(CVPixelBufferGetBaseAddress(pb)).assumingMemoryBound(to: UInt8.self)
        let stride = CVPixelBufferGetBytesPerRow(pb)
        for y in 0..<3 { for x in 0..<20 { base[y * stride + x] = UInt8(y * 20 + x) } }
        CVPixelBufferUnlockBaseAddress(pb, [])
        let image = try #require(PixelBufferConversion.bgraImage(from: pb, width: 5))
        #expect(image.width == 5)
        #expect(image.height == 3)
        #expect(image.pixels.count == 60)
        #expect(image.pixels[0] == 0)
        #expect(image.pixels[20] == 20)
        #expect(image.pixels[59] == 59)
    }

    @Test func reusedDetectorHandlesRepeatedCalls() throws {
        let detector = HandPoseDetector()
        let blank = BGRAImage(width: 64, height: 48, pixels: [UInt8](repeating: 128, count: 64 * 48 * 4))
        let cg = try #require(PixelBufferConversion.cgImage(from: blank))
        for _ in 0..<3 {
            let hands = try detector.detect(in: cg)
            #expect(hands.isEmpty)
        }
    }

    @Test(.enabled(if: latencyCameraUsable)) func liveTimedFramesCarryLatencySplit() async throws {
        let session = DeskCameraSession()
        let box = TimedBox()
        session.onFrameTimed = { box.add($0, $1) }
        try session.start(cameraID: nil)
        defer { session.stop() }
        for _ in 0..<40 where box.count < 5 { try await Task.sleep(nanoseconds: 100_000_000) }
        let item = try #require(box.first)
        #expect(item.0.image.width == 960)
        #expect(item.1.processing >= 0)
        #expect(item.1.processing < 0.2)
        #expect(item.1.cameraDelay > 0)
    }
}

@Suite struct StartActionTests {
    @Test func notRunningStarts() {
        let a = DeskCameraSession.startAction(running: false, activeCameraID: nil, requestedID: "A")
        #expect(a == .start)
    }

    @Test func sameCameraIsNoOp() {
        let a = DeskCameraSession.startAction(running: true, activeCameraID: "A", requestedID: "A")
        #expect(a == .none)
    }

    @Test func differentCameraReconfigures() {
        let a = DeskCameraSession.startAction(running: true, activeCameraID: "A", requestedID: "B")
        #expect(a == .reconfigure)
    }

    @Test func staleActiveIDAfterStopStarts() {
        let a = DeskCameraSession.startAction(running: false, activeCameraID: "A", requestedID: "B")
        #expect(a == .start)
    }
}

@Suite struct FailedReconfigureTests {
    @Test func startAfterFailedReconfigureStartsAgain() {
        // After a failed reconfigure the session resets to not-running with no active camera.
        let a = DeskCameraSession.startAction(running: false, activeCameraID: nil, requestedID: "old")
        #expect(a == .start)
    }
}

@Suite struct FrameRatePolicyTests {
    @Test func lockedTargetsThirtyWhenSupported() {
        let t = FrameRatePolicy.targetFPS(for: .locked30, supported: [1.0...30.0])
        #expect(t == 30.0)
    }

    @Test func lockedClampsToSupportedRange() {
        let low = FrameRatePolicy.targetFPS(for: .locked30, supported: [1.0...24.0])
        #expect(low == 24.0)
        let high = FrameRatePolicy.targetFPS(for: .locked30, supported: [60.0...120.0])
        #expect(high == 60.0)
    }

    @Test func lockedPicksNearestOfSeveralRanges() {
        let t = FrameRatePolicy.targetFPS(for: .locked30, supported: [1.0...10.0, 25.0...28.0])
        #expect(t == 28.0)
    }

    @Test func autoAndEmptyRangesLeaveRateToCamera() {
        let auto = FrameRatePolicy.targetFPS(for: .auto, supported: [1.0...30.0])
        #expect(auto == nil)
        let empty = FrameRatePolicy.targetFPS(for: .locked30, supported: [])
        #expect(empty == nil)
    }

    @Test func reapplyDetectsDriftedDurations() {
        let ok = FrameRatePolicy.needsReapply(targetFPS: 30, minDuration: 1.0 / 30, maxDuration: 1.0 / 30)
        #expect(!ok)
        let reset = FrameRatePolicy.needsReapply(targetFPS: 30, minDuration: 1.0 / 30, maxDuration: 1.0 / 15)
        #expect(reset)
        let auto = FrameRatePolicy.needsReapply(targetFPS: nil, minDuration: 1.0 / 30, maxDuration: 1.0 / 15)
        #expect(!auto)
    }

    @Test func rollingAverageSeedsThenSmooths() {
        let seed = FrameRatePolicy.rolling(previous: 0, instant: 30)
        #expect(seed == 30)
        let next = FrameRatePolicy.rolling(previous: 30, instant: 20)
        #expect(abs(next - 29) < 1e-9)
    }

    @Test func timingDefaultsCameraFPSToZero() {
        let t = CaptureTiming(cameraDelay: 0.01, processing: 0.01)
        #expect(t.cameraFPS == 0)
    }
}
