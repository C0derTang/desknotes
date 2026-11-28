import DeskNotesCore
import Foundation

do {
    let options = try ReplayOptions.parse(Array(CommandLine.arguments.dropFirst()))
    switch options.command {
    case .synthetic: runSyntheticCommand(options)
    case .recording: try runRecordingCommand(options)
    case .bench: runBenchCommand(options)
    case .record: try runRecordCommand(options)
    case .live: try runLiveCommand(options)
    case .label: try runLabelCommand(options)
    }
} catch let error as UsageError {
    FileHandle.standardError.write(Data("error: \(error.message)\n\(ReplayOptions.usage)\n".utf8))
    exit(2)
} catch {
    FileHandle.standardError.write(Data("error: \(error)\n".utf8))
    exit(1)
}
