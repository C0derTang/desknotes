import DeskNotesCore
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// One line of hands.jsonl.
struct RecordedFrame: Codable {
    var index: Int
    var timestamp: TimeInterval
    var hands: [HandObservation]
}

/// `recording.json`: the size of the stored frames and of the analysis image they are downsampled to on replay.
/// Recordings without this file (older ones) hold analysis-size frames that replay as they are.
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
}

/// Writes frames to a recording directory: frames/000001.jpg (analysis res, or the camera's full res when a
/// full-resolution image is passed to `append`) + hands.jsonl (timestamp + hands) + recording.json (frame sizes).
/// Not thread-safe: call from one queue.
public final class FrameRecorder {
    private let directory: URL
    private let framesDirectory: URL
    private let handle: FileHandle
    private let encoder = JSONEncoder()
    private var count = 0
    private var infoWritten = false
    /// JPEG quality in 0...1 (0.9 for analysis-size frames; full-resolution frames default lower, see `init`).
    public let jpegQuality: Double

    /// Creates the recording files in `directory`. `jpegQuality` applies to every frame written.
    public init(directory: URL, jpegQuality: Double = 0.9) throws {
        self.jpegQuality = jpegQuality
        self.directory = directory
        framesDirectory = directory.appendingPathComponent("frames", isDirectory: true)
        try FileManager.default.createDirectory(at: framesDirectory, withIntermediateDirectories: true)
        let jsonl = directory.appendingPathComponent("hands.jsonl")
        FileManager.default.createFile(atPath: jsonl.path, contents: nil)
        handle = try FileHandle(forWritingTo: jsonl)
    }

    /// Appends one frame (JPEG + one jsonl line). With `fullResolution` the JPEG holds that image instead of
    /// `frame.image`; the hands and replay stay in analysis-image terms (replay downsamples it to `frame.image`'s size).
    public func append(_ frame: FrameInput, fullResolution: BGRAImage? = nil) throws {
        count += 1
        let stored = fullResolution ?? frame.image
        if !infoWritten {
            let info = RecordingInfo(
                frameWidth: stored.width, frameHeight: stored.height, analysisWidth: frame.image.width,
                analysisHeight: frame.image.height)
            try JSONEncoder().encode(info).write(to: directory.appendingPathComponent(RecordingInfo.fileName))
            infoWritten = true
        }
        guard let cg = PixelBufferConversion.cgImage(from: stored) else {
            throw RecordingError.imageEncodingFailed
        }
        let url = framesDirectory.appendingPathComponent(String(format: "%06d.jpg", count))
        guard let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.jpeg.identifier as CFString, 1, nil)
        else { throw RecordingError.imageEncodingFailed }
        CGImageDestinationAddImage(dest, cg, [kCGImageDestinationLossyCompressionQuality: jpegQuality] as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { throw RecordingError.imageEncodingFailed }
        var line = try encoder.encode(RecordedFrame(index: count, timestamp: frame.timestamp, hands: frame.hands))
        line.append(0x0A)
        try handle.write(contentsOf: line)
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
    /// The recording's stored/analysis frame sizes; nil for recordings that predate `recording.json`.
    public let info: RecordingInfo?

    public init(directory: URL) throws {
        self.directory = directory
        let infoURL = directory.appendingPathComponent(RecordingInfo.fileName)
        info = try? JSONDecoder().decode(RecordingInfo.self, from: Data(contentsOf: infoURL))
        let text = try String(contentsOf: directory.appendingPathComponent("hands.jsonl"), encoding: .utf8)
        let decoder = JSONDecoder()
        records = try text.split(separator: "\n").map { try decoder.decode(RecordedFrame.self, from: Data($0.utf8)) }
    }

    /// Number of recorded frames.
    public var count: Int { records.count }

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
