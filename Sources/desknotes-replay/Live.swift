import AVFoundation
import DeskNotesCapture
import DeskNotesCore
import Foundation

private func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data("error: \(message)\n".utf8))
    exit(1)
}

/// Picks the camera whose name contains `substring` (case-insensitive), or nil for the default.
func pickCamera(_ substring: String?) throws -> String? {
    guard let substring else { return nil }
    let cameras = CameraDiscovery.availableCameras()
    guard let match = cameras.first(where: { $0.name.localizedCaseInsensitiveContains(substring) }) else {
        let names = cameras.map(\.name).joined(separator: ", ")
        throw UsageError(message: "no camera matching '\(substring)' (available: \(names))")
    }
    return match.id
}

private func ensureCameraAccess() {
    switch CameraDiscovery.authorizationStatus() {
    case .authorized: return
    case .notDetermined:
        let sem = DispatchSemaphore(value: 0)
        nonisolated(unsafe) var granted = false
        Task {
            granted = await CameraDiscovery.requestAccess()
            sem.signal()
        }
        sem.wait()
        if !granted { fail("camera access denied") }
    default: fail("camera access denied; grant it to this terminal in System Settings > Privacy & Security")
    }
}

/// Runs `capture` for `seconds` (or until SIGINT) on the main run loop, then calls `finish` and exits.
private func runCapture(
    options: ReplayOptions, configure: (DeskCameraSession) -> Void, finish: @escaping () -> Void
) throws -> Never {
    ensureCameraAccess()
    let cameraID = try pickCamera(options.camera)
    let session = DeskCameraSession()
    configure(session)
    do { try session.start(cameraID: cameraID) } catch { fail("cannot start camera: \(error)") }

    var finished = false
    let stop: () -> Void = {
        if finished { return }
        finished = true
        session.stop()
        // let in-flight frames drain off the capture queue before summarizing
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.3) {
            finish()
            exit(0)
        }
    }
    signal(SIGINT, SIG_IGN)
    let sigint = DispatchSource.makeSignalSource(signal: SIGINT, queue: .main)
    sigint.setEventHandler(handler: stop)
    sigint.resume()
    let timer = DispatchSource.makeTimerSource(queue: .main)
    timer.schedule(deadline: .now() + (options.seconds ?? 5))
    timer.setEventHandler(handler: stop)
    timer.resume()
    dispatchMain()
}

/// Serializes frame handling off the capture queue's callbacks.
private final class RecordSink: @unchecked Sendable {
    let lock = NSLock()
    let recorder: FrameRecorder
    var written = 0
    var first: Double?
    var last: Double = 0
    var error: Error?
    init(_ r: FrameRecorder) { recorder = r }

    func append(_ frame: FrameInput) {
        lock.lock()
        defer { lock.unlock() }
        guard error == nil else { return }
        do {
            try recorder.append(frame)
            written += 1
            if first == nil { first = frame.timestamp }
            last = frame.timestamp
        } catch { self.error = error }
    }
}

func runRecordCommand(_ options: ReplayOptions) throws {
    let dir = URL(fileURLWithPath: options.recordingDir!)
    let sink = RecordSink(try FrameRecorder(directory: dir))
    let wall = Date()
    try runCapture(
        options: options, configure: { $0.onFrame = { sink.append($0) } },
        finish: {
            sink.lock.lock()
            defer { sink.lock.unlock() }
            try? sink.recorder.finish()
            let span = sink.last - (sink.first ?? sink.last)
            let fps = span > 0 ? Double(sink.written - 1) / span : 0
            print("recorded \(sink.written) frames to \(dir.path) in \(String(format: "%.1f", span))s")
            print(String(format: "delivered fps %.2f (wall %.1fs)", fps, Date().timeIntervalSince(wall)))
            if let e = sink.error { print("warning: recording stopped early: \(e)") }
        })
}

private final class LiveSink: @unchecked Sendable {
    let lock = NSLock()
    var engine: TrackingEngine
    var acc = RunAccumulator()
    var windows = SecondAggregator()
    var windowRows: [WindowStats] = []
    let json: Bool
    init(engine: TrackingEngine, json: Bool) {
        self.engine = engine
        self.json = json
    }

    func handle(_ frame: FrameInput) {
        lock.lock()
        defer { lock.unlock() }
        let out = engine.process(frame)
        acc.add(timestamp: frame.timestamp, output: out)
        for case .began(let p, let time) in out.ink where !json {
            print(String(format: "ink began t=%.3f desk=(%.4f, %.4f)", time, p.x, p.y))
        }
        if let done = windows.add(timestamp: frame.timestamp, output: out) {
            windowRows.append(done)
            if !json { print(done.line()) }
        }
    }
}

func runLiveCommand(_ options: ReplayOptions) throws {
    var mapping: any DeskMapping = IdentityDeskMapping()
    if let path = options.calibrationPath {
        let data = try Data(contentsOf: URL(fileURLWithPath: path))
        mapping = try Calibration.decoded(from: data).makeMapping()
    }
    let sink = LiveSink(engine: makeEngine(makeStages(options, mapping: mapping), mapping: mapping), json: options.json)
    try runCapture(
        options: options, configure: { $0.onFrame = { sink.handle($0) } },
        finish: {
            sink.lock.lock()
            defer { sink.lock.unlock() }
            if let last = sink.windows.flush() {
                sink.windowRows.append(last)
                if !options.json { print(last.line()) }
            }
            let acc = sink.acc
            let result = RunResult(name: "live", frames: acc.frames, metrics: acc.metrics())
            if options.json {
                printJSON(Report(mode: "live", results: [result] + timingRows(acc.timings)))
                return
            }
            print("live: \(acc.frames) frames")
            let m = result.metrics
            for key in m.keys.sorted() { print(String(format: "  %-20@ %.4f", key as NSString, m[key]!)) }
            print("")
            printTable(
                timingRows(acc.timings),
                columns: [("mean_ms", "mean ms", 3), ("p95_ms", "p95 ms", 3), ("max_ms", "max ms", 3)])
            print("")
        })
}
