import DeskNotesCore
import Foundation

/// 8-bit RGB color (marker color picked from the camera preview).
struct RGB8: Codable, Equatable, Sendable {
    var r: UInt8
    var g: UInt8
    var b: UInt8
}

/// How the pen tip is located. Raw values match `PenTipDetector.Mode` (#7) so the swap is a `rawValue` round trip.
enum TipDetectionMode: String, Codable, CaseIterable, Sendable {
    case auto
    case colorMarker
}

/// Pen-tip stage settings (generic; `StageFactory` translates them into the detector's parameters).
struct TipSettings: Codable, Equatable, Sendable {
    var mode: TipDetectionMode = .auto
    var markerColor = RGB8(r: 230, g: 40, b: 60)
    var markerTolerance: Double = 0.12
}

/// Contact (pen-down) stage settings; mirror `ContactEstimator.Parameters`. The settings UI edits only the thresholds
/// and frame counts, but the fusion weights are persisted too so tuned defaults can ship later.
struct ContactSettings: Codable, Equatable, Sendable {
    var downThreshold: Double
    var upThreshold: Double
    var framesToDown: Int
    var framesToUp: Int
    var weights: [String: Double]

    init() { self.init(ContactEstimator.Parameters()) }

    init(_ p: ContactEstimator.Parameters) {
        downThreshold = p.downThreshold
        upThreshold = p.upThreshold
        framesToDown = p.framesToDown
        framesToUp = p.framesToUp
        weights = p.weights
    }

    /// Decodes via `ContactEstimator.Parameters`, so missing fields and weight keys fall back to defaults.
    init(from decoder: any Decoder) throws {
        self.init(try ContactEstimator.Parameters(from: decoder))
    }

    func encode(to encoder: any Encoder) throws { try parameters.encode(to: encoder) }

    /// The estimator parameters these settings describe.
    var parameters: ContactEstimator.Parameters {
        var p = ContactEstimator.Parameters()
        p.downThreshold = downThreshold
        p.upThreshold = upThreshold
        p.framesToDown = framesToDown
        p.framesToUp = framesToUp
        p.weights = weights
        return p
    }
}

/// Every user-tunable tracking setting, persisted as one JSON blob in UserDefaults.
struct TrackingSettings: Codable, Equatable, Sendable {
    var penDownMode: PenDownMode = .auto
    var tip = TipSettings()
    var contact = ContactSettings()
    /// Experimental: capture the ink the camera sees (`TrackingEngine.Configuration.inkCapture`) and show it on the
    /// canvas in place of the tracked strokes it is credited to. Off by default.
    var captureInk = false

    init() {}

    private enum CodingKeys: String, CodingKey { case penDownMode, tip, contact, captureInk }

    /// Missing keys (settings saved by older versions) fall back to defaults.
    init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        penDownMode = try c.decodeIfPresent(PenDownMode.self, forKey: .penDownMode) ?? .auto
        tip = try c.decodeIfPresent(TipSettings.self, forKey: .tip) ?? TipSettings()
        contact = try c.decodeIfPresent(ContactSettings.self, forKey: .contact) ?? ContactSettings()
        captureInk = try c.decodeIfPresent(Bool.self, forKey: .captureInk) ?? false
    }

    /// True when switching from `other` requires rebuilding the pipeline stages (not just the engine configuration).
    func stagesDiffer(from other: TrackingSettings) -> Bool {
        tip != other.tip || contact != other.contact || captureInk != other.captureInk
    }

    /// Clamps values into sane ranges (up threshold strictly below the down threshold, frame counts ≥ 1).
    func validated() -> TrackingSettings {
        var s = self
        s.contact.downThreshold = min(max(s.contact.downThreshold, 0.1), 0.99)
        s.contact.upThreshold = min(max(s.contact.upThreshold, 0.01), s.contact.downThreshold - 0.05)
        s.contact.framesToDown = min(max(s.contact.framesToDown, 1), 10)
        s.contact.framesToUp = min(max(s.contact.framesToUp, 1), 10)
        s.tip.markerTolerance = min(max(s.tip.markerTolerance, 0.02), 0.5)
        return s
    }
}

/// UserDefaults persistence for tracking settings and the desk calibration.
enum SettingsStore {
    private static let settingsKey = "DeskNotes.trackingSettings.v1"
    private static let calibrationKey = "DeskNotes.calibration.v1"

    static func loadSettings(_ defaults: UserDefaults = .standard) -> TrackingSettings {
        guard let data = defaults.data(forKey: settingsKey),
            let s = try? JSONDecoder().decode(TrackingSettings.self, from: data)
        else { return TrackingSettings() }
        return s.validated()
    }

    static func save(_ settings: TrackingSettings, _ defaults: UserDefaults = .standard) {
        if let data = try? JSONEncoder().encode(settings) { defaults.set(data, forKey: settingsKey) }
    }

    static func loadCalibration(_ defaults: UserDefaults = .standard) -> Calibration {
        guard let data = defaults.data(forKey: calibrationKey), let c = try? Calibration.decoded(from: data)
        else { return Calibration() }
        return c
    }

    static func save(_ calibration: Calibration, _ defaults: UserDefaults = .standard) {
        if let data = try? calibration.encoded() { defaults.set(data, forKey: calibrationKey) }
    }
}
