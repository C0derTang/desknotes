// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "DeskNotes",
    platforms: [.macOS(.v14)],
    products: [
        .library(name: "DeskNotesCore", targets: ["DeskNotesCore"]),
        .executable(name: "DeskNotesApp", targets: ["DeskNotesApp"]),
        .executable(name: "desknotes-replay", targets: ["desknotes-replay"]),
    ],
    targets: [
        // Pure, deterministic logic. Foundation/CoreGraphics/simd only — no AVFoundation, Vision, AppKit, SwiftUI.
        .target(name: "DeskNotesCore"),
        // Camera capture (AVFoundation) + Vision hand pose adapter + frame conversion.
        .target(
            name: "DeskNotesCapture",
            dependencies: ["DeskNotesCore"],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        // Synthetic desk scenes (desk, hand, pen, shadow, ink) for deterministic tests and replay fixtures.
        .target(name: "DeskNotesTestSupport", dependencies: ["DeskNotesCore"]),
        // SwiftUI macOS app.
        .executableTarget(
            name: "DeskNotesApp",
            dependencies: ["DeskNotesCore", "DeskNotesCapture", "DeskNotesTestSupport"],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        // Offline replay / evaluation CLI.
        .executableTarget(
            name: "desknotes-replay",
            dependencies: ["DeskNotesCore", "DeskNotesCapture", "DeskNotesTestSupport"],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .testTarget(
            name: "desknotes-replayTests",
            dependencies: ["desknotes-replay", "DeskNotesCore"],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .testTarget(name: "DeskNotesCoreTests", dependencies: ["DeskNotesCore", "DeskNotesTestSupport"]),
        .testTarget(
            name: "DeskNotesCaptureTests",
            dependencies: ["DeskNotesCapture", "DeskNotesCore"],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
    ]
)
