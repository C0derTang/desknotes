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

public enum RecordingError: Error {
    case imageEncodingFailed
    case imageDecodingFailed(String)
}

/// Writes frames to a recording directory: frames/000001.jpg (analysis res) + hands.jsonl (timestamp + hands).
public final class FrameRecorder {
    private let directory: URL
    private let framesDirectory: URL
    private let handle: FileHandle
    private let encoder = JSONEncoder()
    private var count = 0

    public init(directory: URL) throws {
        self.directory = directory
        framesDirectory = directory.appendingPathComponent("frames", isDirectory: true)
        try FileManager.default.createDirectory(at: framesDirectory, withIntermediateDirectories: true)
        let jsonl = directory.appendingPathComponent("hands.jsonl")
        FileManager.default.createFile(atPath: jsonl.path, contents: nil)
        handle = try FileHandle(forWritingTo: jsonl)
    }

    /// Appends one frame (JPEG + one jsonl line).
    public func append(_ frame: FrameInput) throws {
        count += 1
        guard let cg = PixelBufferConversion.cgImage(from: frame.image) else {
            throw RecordingError.imageEncodingFailed
        }
        let url = framesDirectory.appendingPathComponent(String(format: "%06d.jpg", count))
        guard let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.jpeg.identifier as CFString, 1, nil)
        else { throw RecordingError.imageEncodingFailed }
        CGImageDestinationAddImage(dest, cg, [kCGImageDestinationLossyCompressionQuality: 0.9] as CFDictionary)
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

    public init(directory: URL) throws {
        self.directory = directory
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
        return AnyIterator {
            while i < recs.count {
                let r = recs[i]
                i += 1
                let url = dir.appendingPathComponent("frames").appendingPathComponent(
                    String(format: "%06d.jpg", r.index))
                guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
                    let cg = CGImageSourceCreateImageAtIndex(src, 0, nil),
                    let img = PixelBufferConversion.bgraImage(from: cg, width: nil)
                else { continue }
                return FrameInput(timestamp: r.timestamp, image: img, hands: r.hands)
            }
            return nil
        }
    }
}
