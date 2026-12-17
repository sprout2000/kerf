import SwiftUI

@main
struct KerfApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    var body: some Scene {
        Window("Kerf", id: "main") {
            ContentView()
                .environmentObject(appDelegate.model)
        }
        .defaultSize(width: 1200, height: 780)
        .commands {
            KerfCommands(model: appDelegate.model)
        }
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    let model = EditorModel()
    private var keyMonitor: Any?

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Single-key shortcuts (Space, I, O, arrows …) are handled here so that
        // they work no matter which view currently has focus.
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, self.shouldHandle(event) else { return event }
            return self.model.handleKey(event) ? nil : event
        }
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        if let url = urls.first {
            model.open(url)
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        true
    }

    private func shouldHandle(_ event: NSEvent) -> Bool {
        guard NSApp.modalWindow == nil,
              let window = event.window,
              window.attachedSheet == nil,
              window.sheetParent == nil,
              !(window is NSPanel)
        else { return false }
        // Let text fields receive their own keystrokes.
        if window.firstResponder is NSText { return false }
        return true
    }
}

struct KerfCommands: Commands {
    @ObservedObject var model: EditorModel

    var body: some Commands {
        CommandGroup(replacing: .newItem) {
            Button("Open…") { model.presentOpenPanel() }
                .keyboardShortcut("o")
        }
        CommandGroup(replacing: .saveItem) {
            Button("Export…") { model.isExportSheetPresented = true }
                .keyboardShortcut("e")
                .disabled(!model.canExport)
            Button("Save Snapshot…") { model.saveSnapshot() }
                .keyboardShortcut("s", modifiers: [.command, .shift])
                .disabled(!model.hasVideo)
        }
        CommandMenu("Playback") {
            Button("Play / Pause    Space") { model.togglePlay() }
            Divider()
            Button("Previous Frame    ←") { model.stepFrame(-1) }
            Button("Next Frame    →") { model.stepFrame(1) }
            Button("Back 1 Second    ⇧←") { model.seek(by: -1) }
            Button("Forward 1 Second    ⇧→") { model.seek(by: 1) }
            Divider()
            Button("Previous Keyframe    ↑") { model.jumpToKeyframe(forward: false) }
            Button("Next Keyframe    ↓") { model.jumpToKeyframe(forward: true) }
        }
        CommandMenu("Segment") {
            Button("Set Cut Start    I") { model.setStart() }
            Button("Set Cut End    O") { model.setEnd() }
            Divider()
            Button("New Segment at Playhead    N") { model.addSegment() }
            Button("Split Segment at Playhead    S") { model.splitSelectedSegment() }
            Button("Delete Segment    ⌫") { model.deleteSelectedSegment() }
            Divider()
            Button("Go to Segment Start    [") { model.jumpToSelectedEdge(start: true) }
            Button("Go to Segment End    ]") { model.jumpToSelectedEdge(start: false) }
        }
    }
}
