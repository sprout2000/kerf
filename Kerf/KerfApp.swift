import AVKit
import Combine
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
    private var exportObservation: AnyCancellable?
    /// Windows that can't be closed until the export ends.
    private var heldWindows: [NSWindow] = []

    /// Asks whether to stop the running export and quit. Tests replace it.
    var confirmQuitWhileExporting: () -> Bool = {
        let alert = NSAlert()
        alert.messageText = String(localized: "An export is still in progress.")
        alert.informativeText = String(localized: "If you quit now, the unfinished file is discarded.")
        alert.addButton(withTitle: String(localized: "Continue Exporting"))
        alert.addButton(withTitle: String(localized: "Stop and Quit"))
        return alert.runModal() == .alertSecondButtonReturn
    }
    /// Quits after `.terminateLater`. Tests replace it.
    var quit: () -> Void = { NSApp.reply(toApplicationShouldTerminate: true) }
    /// How long quitting waits for a volume that may not respond.
    var quitLimit = Duration.seconds(5)

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Single-key shortcuts (Space, I, O, arrows …) are handled here so that
        // they work no matter which view currently has focus.
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, self.shouldHandle(event) else { return event }
            return self.model.handleKey(event) ? nil : event
        }
        // Closing the window quits the app. Keep it open during an export, so the progress and
        // Cancel stay in reach; quitting asks first.
        exportObservation = model.$isExporting.sink { [weak self] isExporting in
            guard let self else { return }
            // Remember them: a window minimized or hidden meanwhile can't become main.
            heldWindows.forEach { $0.styleMask.insert(.closable) }
            heldWindows = isExporting ? NSApp.windows.filter(\.canBecomeMain) : []
            heldWindows.forEach { $0.styleMask.remove(.closable) }
        }
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        model.open(urls)
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        true
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard model.isExporting || model.isSavingSnapshots else { return .terminateNow }
        if model.isExporting, !confirmQuitWhileExporting() { return .terminateCancel }
        Task {
            // A snapshot that fails now isn't reported: an alert could hold up a logout or shutdown.
            await model.finishForQuitting(within: quitLimit)
            quit()
        }
        return .terminateLater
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
        let isSpace = event.keyCode == 49
        return !(isSpace && Self.isControlFocused(window.firstResponder,
                                                  keyboardNavigation: NSApp.isFullKeyboardAccessEnabled))
    }

    /// Whether Space should press the focused control, such as a button reached with Tab. That
    /// needs the system's keyboard navigation. SwiftUI uses several kinds of views for controls,
    /// so this rules out what has the focus otherwise: the window, the segment list or the video.
    static func isControlFocused(_ responder: NSResponder?, keyboardNavigation: Bool) -> Bool {
        guard keyboardNavigation, let responder else { return false }
        if responder is NSWindow || responder is NSTableView { return false }
        let ancestors = sequence(first: responder as? NSView, next: { $0?.superview }).prefix { $0 != nil }
        return !ancestors.contains { $0 is AVPlayerView }
    }
}

struct KerfCommands: Commands {
    @ObservedObject var model: EditorModel

    var body: some Commands {
        CommandGroup(replacing: .newItem) {
            Button("Open…") { model.presentOpenPanel() }
                .keyboardShortcut("o")
                .disabled(!model.canOpen)
            Divider()
            // Not in place of `.saveItem`, which has the standard Close command.
            Button("Export…") { model.presentExportSheet() }
                .keyboardShortcut("e")
                .disabled(!model.canExport)
            Button("Save Snapshot…") { model.saveSnapshot() }
                .keyboardShortcut("s", modifiers: [.command, .shift])
                .disabled(!model.canSaveSnapshot)
        }
        CommandMenu("Playback") {
            Group {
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
            .disabled(!model.canEdit)
        }
        CommandMenu("Segment") {
            Group {
                Button("Set Cut Start    I") { model.setStart() }
                Button("Set Cut End    O") { model.setEnd() }
                Divider()
                Button("New Segment at Playhead    N") { model.addSegment() }
                Button("Split Segment at Playhead    S") { model.splitSelectedSegment() }
                Button("Delete Segment    ⌫") { model.deleteSelectedSegment() }
                Toggle("Include in Export    E", isOn: Binding(get: { model.selectedSegment?.isEnabled ?? false },
                                                               set: { _ in model.toggleSelectedSegment() }))
                Divider()
                Button("Go to Segment Start    [") { model.jumpToSelectedEdge(start: true) }
                Button("Go to Segment End    ]") { model.jumpToSelectedEdge(start: false) }
            }
            .disabled(!model.canEdit)
        }
    }
}
