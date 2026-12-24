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
            KerfCommands(model: appDelegate.model, state: appDelegate.menuState)
        }
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    let model = EditorModel()
    private(set) lazy var menuState = MenuState(model: model)
    private var keyMonitor: Any?
    private var exportObservation: AnyCancellable?
    /// Windows that can't be closed until the export ends.
    private var heldWindows: [NSWindow] = []
    private var closeGuard: WindowCloseGuard?
    private var windowObservation: AnyCancellable?

    /// Asks whether to stop the running export and quit. Tests replace it.
    var confirmQuitWhileExporting: () -> Bool = {
        let alert = NSAlert()
        alert.messageText = String(localized: "An export is still in progress.")
        alert.informativeText = String(localized: "If you quit now, the unfinished file is discarded.")
        alert.addButton(withTitle: String(localized: "Continue Exporting"))
        alert.addButton(withTitle: String(localized: "Stop and Quit"))
        return AppDelegate.runInFront(alert) == .alertSecondButtonReturn
    }
    /// Asks whether to quit and lose the segments. Tests replace it.
    lazy var confirmQuitLosingSegments: () -> Bool = { [unowned self] in
        model.player.pause()
        let alert = model.discardAlert(title: String(localized: "Discard your segments and quit?"),
                                       button: String(localized: "Discard and Quit"))
        return AppDelegate.runInFront(alert) == .alertFirstButtonReturn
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
            if self.model.handleKey(event) { return nil }
            // The video has its own keys, such as Space, which must not work behind an export.
            if !self.model.canEdit, Self.isForPlayer(event, focus: event.window?.firstResponder) {
                // Some menu shortcuts have no Command key, such as Globe-F for full screen.
                _ = NSApp.mainMenu?.performKeyEquivalent(with: event)
                return nil
            }
            return event
        }
        // Closing the window quits the app, which may ask first. By then the window would be gone, so
        // quit instead of closing it. SwiftUI may create the window later, or replace it.
        windowObservation = NotificationCenter.default.publisher(for: NSWindow.didBecomeMainNotification)
            .compactMap { $0.object as? NSWindow }
            .merge(with: NSApp.windows.publisher)
            .filter { $0.isEditorWindow && !($0.delegate is WindowCloseGuard) }
            .sink { [weak self] window in
                self?.closeGuard = WindowCloseGuard(window) {
                    // Quitting again would no longer wait for snapshots.
                    if self?.model.isQuitting != true { NSApp.terminate(nil) }
                }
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
        if model.isExporting {
            guard confirmQuitWhileExporting() else { return .terminateCancel }
        } else if model.hasSegmentsToLose {
            guard confirmQuitLosingSegments() else { return .terminateCancel }
        }
        guard model.isExporting || model.isSavingSnapshots else { return .terminateNow }
        Task {
            // A snapshot that fails now isn't reported: an alert could hold up a logout or shutdown.
            await model.finishForQuitting(within: quitLimit)
            quit()
        }
        return .terminateLater
    }

    /// The Dock can quit an app that is hidden or behind others, where nobody would see the question.
    private static func runInFront(_ alert: NSAlert) -> NSApplication.ModalResponse {
        // Once the alert is open: before, a hidden app would only be shown, but stay behind others.
        RunLoop.main.perform(inModes: [.modalPanel]) { NSApp.activate(ignoringOtherApps: true) }
        return alert.runModal()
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
        // Let Space press a focused control.
        if event.keyCode == 49,
           Self.isControlFocused(window.firstResponder, keyboardNavigation: NSApp.isFullKeyboardAccessEnabled) {
            return false
        }
        return true
    }

    /// Whether Space should press the focused control, such as a button reached with Tab. That
    /// needs the system's keyboard navigation. SwiftUI uses several kinds of views for controls,
    /// so this rules out what has the focus otherwise: the window, the segment list or the video.
    static func isControlFocused(_ responder: NSResponder?, keyboardNavigation: Bool) -> Bool {
        guard keyboardNavigation, let responder else { return false }
        if responder is NSWindow || responder is NSTableView { return false }
        return !isInPlayer(responder)
    }

    /// Whether the video would get the key. Command shortcuts, Tab and Escape do something else.
    static func isForPlayer(_ event: NSEvent, focus responder: NSResponder?) -> Bool {
        guard let responder, isInPlayer(responder) else { return false }
        return !event.modifierFlags.contains(.command) && ![48, 53].contains(event.keyCode)  // Tab, Escape
    }

    private static func isInPlayer(_ responder: NSResponder) -> Bool {
        sequence(first: responder, next: \.nextResponder).contains { $0 is AVPlayerView }
    }
}

/// Does something else when the user closes a window. SwiftUI has its own delegate for the window,
/// which still gets everything else.
final class WindowCloseGuard: NSObject, NSWindowDelegate {
    private weak var original: NSWindowDelegate?
    private let onClose: () -> Void

    /// The window doesn't keep its delegate, so the caller must.
    init(_ window: NSWindow, onClose: @escaping () -> Void) {
        original = window.delegate
        self.onClose = onClose
        super.init()
        window.delegate = self
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        onClose()
        return false
    }

    override func responds(to selector: Selector!) -> Bool {
        super.responds(to: selector) || original?.responds(to: selector) == true
    }

    override func forwardingTarget(for selector: Selector!) -> Any? { original }
}

extension NSWindow {
    /// Whether this is the app's own window, not a panel or an alert. A window that is minimized or
    /// hidden can't become main, but still counts.
    var isEditorWindow: Bool { styleMask.contains(.miniaturizable) }
}

/// What the menus show. They don't observe the model itself: it changes all the time while an edge
/// is dragged or an export runs, and each change would rebuild them.
@MainActor
final class MenuState: ObservableObject {
    struct Values: Equatable {
        var canOpen, canEdit, canExport, canSaveSnapshot, isSelectedSegmentEnabled: Bool

        @MainActor
        init(_ model: EditorModel) {
            canOpen = model.canOpen
            canEdit = model.canEdit
            canExport = model.canExport
            canSaveSnapshot = model.canSaveSnapshot
            isSelectedSegmentEnabled = model.selectedSegment?.isEnabled ?? false
        }
    }

    @Published private(set) var values: Values
    private var observation: AnyCancellable?

    init(model: EditorModel) {
        values = Values(model)
        // Sent before a change: the new values can be read only afterwards.
        observation = model.objectWillChange.receive(on: DispatchQueue.main).sink { [weak self] in
            guard let self else { return }
            let values = Values(model)
            if values != self.values { self.values = values }
        }
    }
}

struct KerfCommands: Commands {
    /// For actions only: what the menus show must come from `state`.
    let model: EditorModel
    @ObservedObject var state: MenuState

    var body: some Commands {
        CommandGroup(replacing: .newItem) {
            Button("Open…") { model.presentOpenPanel() }
                .keyboardShortcut("o")
                .disabled(!state.values.canOpen)
            Divider()
            // Not in place of `.saveItem`, which has the standard Close command.
            Button("Export…") { model.presentExportSheet() }
                .keyboardShortcut("e")
                .disabled(!state.values.canExport)
            Button("Save Snapshot…") { model.saveSnapshot() }
                .keyboardShortcut("s", modifiers: [.command, .shift])
                .disabled(!state.values.canSaveSnapshot)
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
            .disabled(!state.values.canEdit)
        }
        CommandMenu("Segment") {
            Group {
                Button("Set Cut Start    I") { model.setStart() }
                Button("Set Cut End    O") { model.setEnd() }
                Divider()
                Button("New Segment at Playhead    N") { model.addSegment() }
                Button("Split Segment at Playhead    S") { model.splitSelectedSegment() }
                Button("Delete Segment    ⌫") { model.deleteSelectedSegment() }
                Toggle("Include in Export    E", isOn: Binding(get: { state.values.isSelectedSegmentEnabled },
                                                               set: { _ in model.toggleSelectedSegment() }))
                Divider()
                Button("Go to Segment Start    [") { model.jumpToSelectedEdge(start: true) }
                Button("Go to Segment End    ]") { model.jumpToSelectedEdge(start: false) }
            }
            .disabled(!state.values.canEdit)
        }
    }
}
