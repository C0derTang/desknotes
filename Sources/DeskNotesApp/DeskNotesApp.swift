import AppKit
import DeskNotesCapture
import DeskNotesCore
import SwiftUI

@main
struct DeskNotesApp: App {
    @StateObject private var model = AppModel()

    init() {
        // Needed when launched via `swift run` (no bundle): become a regular foreground app.
        NSApplication.shared.setActivationPolicy(.regular)
        NSApplication.shared.activate(ignoringOtherApps: true)
    }

    var body: some Scene {
        WindowGroup("DeskNotes") {
            RootView()
                .environmentObject(model)
                .frame(minWidth: 900, minHeight: 600)
        }
        .commands {
            CommandGroup(replacing: .undoRedo) {
                Button("Undo") { model.undo() }
                    .keyboardShortcut("z", modifiers: .command)
                    .disabled(!model.document.canUndo)
                Button("Redo") { model.redo() }
                    .keyboardShortcut("z", modifiers: [.command, .shift])
                    .disabled(!model.document.canRedo)
            }
        }
    }
}

/// Canvas with a toolbar and a trailing inspector (camera preview + settings).
struct RootView: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        CanvasView()
            .inspector(isPresented: $model.showInspector) {
                SettingsView()
                    .inspectorColumnWidth(min: 260, ideal: 300, max: 420)
            }
            .toolbar { ToolbarView() }
            .navigationTitle("DeskNotes")
    }
}
