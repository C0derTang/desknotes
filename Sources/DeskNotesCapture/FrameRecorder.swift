import DeskNotesCore
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// One line of hands.jsonl.
struct RecordedFrame: Codable {
    var index: Int
    var timestamp: TimeInterval
    var hands: [HandObservation]
    /// Size of the stored JPEG; absent in older recordings (and then the frame is analysis-size or described by
    /// `recording.json`).
    var width: Int?
    var height: Int?
}

/// `recording.json`: the analysis image size stored frames are downsampled to on replay, and the size of the first
/// stored frame (each line of hands.jsonl carries its own frame size too: a source switch can change it mid-way).
/// Recordings without this file (older ones) hold analysis-size frames that replay as they are. A file that exists
/// but is unreadable or has non-positive sizes is an error, never "old format".
public struct RecordingInfo: Codable, Equatable, Sendable {
    public var frameWidth: Int
    public var frameHeight: Int
    public var analysisWidth: Int
    public var analysisHeight: Int

    public init(frameWidth: Int, frameHeight: Int, analysisWidth: Int, analysisHeight: Int) {
        self.frameWidth = frameWidth
        self.frameHeight = frameHeight
        self.analysisWidth = analysisWidth
        self.analysisHeight = analysisHeight
    }

    static let fileName = "recording.json"
}

public enum RecordingError: Error {
    case imageEncodingFailed
    case imageDecodingFailed(String)
    case invalidRecordingInfo(String)
}

/// What `FrameRecorder.append` did with a frame.
public enum AppendResult: Equatable, Sendable {
    /// Written to disk.
    case written
    /// A full-resolution camera recording is still waiting for its first native-size frame (frames already in
    /// flight when recording started have none); not stored and not counted as dropped.
    case skippedAwaitingFirstNativeFrame
    /// Not stored: a full-resolution camera recording got a frame without a native copy after it had started.
    case dropped
}

/// Estimates frames missing from a recording from its timestamps (rejected before the recorder or discarded by the
/// camera), using the median frame interval as the nominal one.
public enum RecordingGaps {
    /// Total frames missing between consecutive timestamps (0 with fewer than 3 timestamps).
    public static func missingFrames(timestamps: [TimeInterval]) -> Int {
        guard timestamps.count >= 3 else { return 0 }
        var deltas: [Double] = []
        for i in 1..<timestamps.count where timestamps[i] > timestamps[i - 1] {
            deltas.append(timestamps[i] - timestamps[i - 1])
        }
        guard !deltas.isEmpty else { return 0 }
        let nominal = deltas.sorted()[deltas.count / 2]
        var missing = 0
        for d in deltas {
            let slots = Int((d / nominal).rounded())
            if slots > 1 { missing += slots - 1 }
        }
        return missing
    }
}

/// Writes frames to a recording directory: frames/000001.jpg + hands.jsonl (timestamp, hands, stored size) +
/// recording.json. A full-resolution recording stores native-size frames (JPEG quality `fullResolutionQuality`) and
/// never mixes in analysis-size ones from the same camera; otherwise frames are analysis-size at `analysisQuality`.
/// Not thread-safe: call from one queue.
public final class FrameRecorder {
    private let directory: URL
    private let framesDirectory: URL
    private let handle: FileHandle
    private let encoder = JSONEncoder()
    private var count = 0
    private var infoWritten = false
    private var storedNative = false
    /// Whether this recording keeps native-size camera frames.
    public let fullResolution: Bool
    /// JPEG quality for native-size frames.
    public let fullResolutionQuality: Double
    /// JPEG quality for analysis-size frames.
    public let analysisQuality: Double

    /// Creates the recording files in `directory`.
    public init(
        directory: URL, fullResolution: Bool = false, fullResolutionQuality: Double = 0.8, analysisQuality: Double = 0.9
    ) throws {
        self.fullResolution = fullResolution
        self.fullResolutionQuality = fullResolutionQuality
        self.analysisQuality = analysisQuality
        self.directory = directory
        framesDirectory = directory.appendingPathComponent("frames", isDirectory: true)
        try FileManager.default.createDirectory(at: framesDirectory, withIntermediateDirectories: true)
        let jsonl = directory.appendingPathComponent("hands.jsonl")
        FileManager.default.createFile(atPath: jsonl.path, contents: nil)
        handle = try FileHandle(forWritingTo: jsonl)
    }

    /// Appends one frame (JPEG + one jsonl line). `fullResolution` is the camera's native-size copy of the frame; it
    /// is ignored unless the recorder was created with `fullResolution: true`. In that mode a camera frame without a
    /// native copy is skipped until the first native one arrives and counted as dropped afterwards; pass
    /// `cameraSource: false` for sources that have no native size (they are stored analysis-size).
    @discardableResult
    public func append(_ frame: FrameInput, fullResolution native: BGRAImage? = nil, cameraSource: Bool = true) throws
        -> AppendResult
    {
        var stored = frame.image
        var quality = analysisQuality
        if fullResolution, cameraSource {
            guard let native else { return storedNative ? .dropped : .skippedAwaitingFirstNativeFrame }
            stored = native
            quality = fullResolutionQuality
            storedNative = true
        }
        count += 1
        if !infoWritten {
            let info = RecordingInfo(
                frameWidth: stored.width, frameHeight: stored.height, analysisWidth: frame.image.width,
                analysisHeight: frame.image.height)
            try JSONEncoder().encode(info).write(
                to: directory.appendingPathComponent(RecordingInfo.fileName), options: .atomic)
            infoWritten = true
        }
        guard let cg = PixelBufferConversion.cgImage(from: stored) else {
            throw RecordingError.imageEncodingFailed
        }
        let url = framesDirectory.appendingPathComponent(String(format: "%06d.jpg", count))
        guard let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.jpeg.identifier as CFString, 1, nil)
        else { throw RecordingError.imageEncodingFailed }
        CGImageDestinationAddImage(dest, cg, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { throw RecordingError.imageEncodingFailed }
        var line = try encoder.encode(
            RecordedFrame(
                index: count, timestamp: frame.timestamp, hands: frame.hands, width: stored.width,
                height: stored.height))
        line.append(0x0A)
        try handle.write(contentsOf: line)
        return .written
    }

    /// Flushes and closes the recording.
    public func finish() throws {
        try handle.synchronize()
        try handle.close()
    }
}

/// Reads a recording written by `FrameRecorder`, yielding `FrameInput`s in order.
public struct RecordingReader: Sequence {
    private let directory: URL
    private let records: [RecordedFrame]
    /// The recording's analysis/first-frame sizes; nil only for recordings that predate `recording.json`.
    public let info: RecordingInfo?

    public init(directory: URL) throws {
        self.directory = directory
        let infoURL = directory.appendingPathComponent(RecordingInfo.fileName)
        if FileManager.default.fileExists(atPath: infoURL.path) {
            let decoded: RecordingInfo
            do {
                decoded = try JSONDecoder().decode(RecordingInfo.self, from: Data(contentsOf: infoURL))
            } catch {
                throw RecordingError.invalidRecordingInfo("recording.json is unreadable: \(error)")
            }
            guard decoded.frameWidth > 0, decoded.frameHeight > 0, decoded.analysisWidth > 0,
                decoded.analysisHeight > 0
            else { throw RecordingError.invalidRecordingInfo("recording.json has a non-positive size") }
            info = decoded
        } else {
            info = nil
        }
        let text = try String(contentsOf: directory.appendingPathComponent("hands.jsonl"), encoding: .utf8)
        let decoder = JSONDecoder()
        records = try text.split(separator: "\n").map { try decoder.decode(RecordedFrame.self, from: Data($0.utf8)) }
    }

    /// Number of recorded frames.
    public var count: Int { records.count }

    /// The stored JPEG size of the `index`-th recorded frame; nil for recordings that did not note it per frame.
    public func storedSize(ofFrame index: Int) -> (width: Int, height: Int)? {
        guard records.indices.contains(index), let w = records[index].width, let h = records[index].height else {
            return nil
        }
        return (w, h)
    }

    public func makeIterator() -> AnyIterator<FrameInput> {
        var i = 0
        let dir = directory
        let recs = records
        let analysisWidth = info?.analysisWidth
        return AnyIterator {
            while i < recs.count {
                let r = recs[i]
                i += 1
                let url = dir.appendingPathComponent("frames").appendingPathComponent(
                    String(format: "%06d.jpg", r.index))
                guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
                    let cg = CGImageSourceCreateImageAtIndex(src, 0, nil),
                    var img = PixelBufferConversion.bgraImage(from: cg, width: nil)
                else { continue }
                if let analysisWidth, img.width != analysisWidth {
                    // Full-resolution frame: the live path's conversion gives the analysis image back.
                    guard let scaled = PixelBufferConversion.downscale(img, width: analysisWidth) else { continue }
                    img = scaled
                }
                return FrameInput(timestamp: r.timestamp, image: img, hands: r.hands)
            }
            return nil
        }
    }
}
