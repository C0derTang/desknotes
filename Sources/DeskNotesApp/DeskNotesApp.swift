import AppKit
import DeskNotesCapture
import DeskNotesCore
import SwiftUI

@main
struct DeskNotesApp: App {
    init() {
        // Needed when launched via `swift run` (no bundle): become a regular foreground app.
        NSApplication.shared.setActivationPolicy(.regular)
    }

    var body: some Scene {
        WindowGroup("DeskNotes") {
            Text("DeskNotes \(DeskNotesCore.version)")
                .frame(minWidth: 640, minHeight: 480)
        }
    }
}
