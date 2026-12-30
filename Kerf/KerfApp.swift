import AppKit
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
    private var windowObservation: AnyCancellable?
    private var mountObservation: AnyCancellable?
    /// Tests replace it.
    var workFolders = WorkFolders()

    /// Asks whether to stop the running export and quit. Tests replace it.
    lazy var confirmQuitWhileExporting: () -> Bool = { [unowned self] in
        let alert = NSAlert()
        alert.messageText = String(localized: "An export is still in progress.")
        alert.informativeText = lossesWhileExporting
        alert.addButton(withTitle: String(localized: "Continue Exporting"))
        alert.addButton(withTitle: String(localized: "Stop and Quit"))
        return AppDelegate.runInFront(alert) == .alertSecondButtonReturn
    }
    /// The segments may not be part of the export, and it may fail or end while the question is open.
    var lossesWhileExporting: String {
        let file = String(localized: "If you quit now, the unfinished file is discarded.")
        return model.hasSegmentsToLose ? file + "\n" + model.segmentsLostNote : file
    }
    /// Asks whether to quit and lose the segments. Tests replace it.
    lazy var confirmQuitLosingSegments: () -> Bool = { [unowned self] in
        model.player.pause()
        let alert = model.discardAlert(title: String(localized: "Discard your segments and quit?"),
                                       button: String(localized: "Discard and Quit"))
        return AppDelegate.runInFront(alert) == .alertFirstButtonReturn
    }
    /// Starts quitting, which may ask first. Tests replace it.
    var startQuitting: () -> Void = { NSApp.terminate(nil) }
    /// Quits after `.terminateLater`. Tests replace it.
    var quit: () -> Void = { NSApp.reply(toApplicationShouldTerminate: true) }
    /// How long quitting waits for a volume that may not respond.
    var quitLimit = Duration.seconds(5)

    func applicationDidFinishLaunching(_ notification: Notification) {
        workFolders.removeLeftovers()
        removeLeftoversOnMount(notifiedBy: NSWorkspace.shared.notificationCenter)

        // Single-key shortcuts (Space, I, O, arrows …) are handled here so that
        // they work no matter which view currently has focus.
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self else { return event }
            if shouldHandle(event, keyboardNavigation: NSApp.isFullKeyboardAccessEnabled) {
                return model.handleKey(event) ? nil : event
            }
            return isForListBehindPopover(event) ? nil : event
        }
        // SwiftUI may create the window later, or replace it.
        windowObservation = NotificationCenter.default.publisher(for: NSWindow.didBecomeMainNotification)
            .compactMap { $0.object as? NSWindow }
            .merge(with: NSApp.windows.publisher)
            .filter(\.isEditorWindow)
            .sink { [weak self] in self?.quitInsteadOfClosing($0) }
        exportObservation = model.$isExporting.sink { Self.allowClosing(!$0) }
    }

    /// Closing the window quits the app. It stays open during an export, so the progress and
    /// Cancel stay in reach; quitting asks first.
    static func allowClosing(_ isAllowed: Bool) {
        for window in NSApp.windows where window.isEditorWindow {
            if isAllowed { window.styleMask.insert(.closable) } else { window.styleMask.remove(.closable) }
        }
    }

    /// An external disk may be connected only after the launch.
    func removeLeftoversOnMount(notifiedBy center: NotificationCenter) {
        mountObservation = center.publisher(for: NSWorkspace.didMountNotification)
            .sink { [weak self] _ in self?.workFolders.removeLeftovers() }
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        model.open(urls)
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        true
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard confirmQuit() else {
            // Close All has closed it already. If SwiftUI has replaced it, the earlier one may still be there.
            let windows = NSApp.windows.filter(\.isEditorWindow)
            if !windows.contains(where: { $0.isVisible || $0.isMiniaturized }) {
                windows.last?.makeKeyAndOrderFront(nil)
            }
            return .terminateCancel
        }
        guard model.isExporting || model.isSavingSnapshots else { return .terminateNow }
        Task {
            // A snapshot that fails now isn't reported: an alert could hold up a logout or shutdown.
            await model.finishForQuitting(within: quitLimit)
            quit()
        }
        return .terminateLater
    }

    /// Asks first if something would be lost.
    private func confirmQuit() -> Bool {
        model.isAskingToQuit = true
        defer { model.isAskingToQuit = false }
        // A cancelled export that is still cleaning up can't be continued.
        if model.isExporting, !model.isCancellingExport { return confirmQuitWhileExporting() }
        return !model.hasSegmentsToLose || confirmQuitLosingSegments()
    }

    /// Closing the window quits the app, which may ask first. By then the window would be gone, so don't
    /// even close it. The Close command uses the button's action, too. A delegate of our own could also
    /// refuse, but SwiftUI needs its delegate: without it, opening a file from the Finder loses the window.
    func quitInsteadOfClosing(_ window: NSWindow) {
        let button = window.standardWindowButton(.closeButton)
        button?.target = self
        button?.action = #selector(closeWindow)
        // One that SwiftUI only made during the export; see `allowClosing`.
        if model.isExporting { window.styleMask.remove(.closable) }
    }

    @objc private func closeWindow() {
        // Quitting again would no longer wait for snapshots.
        if !model.isQuitting { startQuitting() }
    }

    /// The Dock can quit an app that is hidden or behind others, where nobody would see the question.
    private static func runInFront(_ alert: NSAlert) -> NSApplication.ModalResponse {
        // Once the alert is open: before, a hidden app would only be shown, but stay behind others.
        RunLoop.main.perform(inModes: [.modalPanel]) {
            MainActor.assumeIsolated { NSApp.activate(ignoringOtherApps: true) }
        }
        return alert.runModal()
    }

    func shouldHandle(_ event: NSEvent, keyboardNavigation: Bool) -> Bool {
        let isSpace = event.keyCode == 49
        guard NSApp.modalWindow == nil,
              let window = event.window,
              window.attachedSheet == nil,
              window.sheetParent == nil
        else { return false }
        // While a popover is open, only Space works, so that the volume being set can be heard. The popovers have
        // nothing for it to press. The arrows are for the slider, and edits behind a popover would be easy to miss.
        // macOS 27 sends the keys to the window behind the popover, even if the slider has the focus.
        if window.hasOpenPopover { return isSpace }
        // In case the keys go to the popover itself, which is a panel. Older versions of macOS weren't checked.
        if window is NSPanel { return isSpace && window.parent?.isEditorWindow == true }
        // Let text fields receive their own keystrokes.
        if window.firstResponder is NSText { return false }
        // Let Space press a focused control.
        if isSpace, Self.isControlFocused(window.firstResponder, keyboardNavigation: keyboardNavigation) {
            return false
        }
        return true
    }

    /// Whether the key would reach the segment list behind an open popover, where the arrows would select
    /// another segment, even with Option. Esc still closes the popover, and Tab moves the focus.
    func isForListBehindPopover(_ event: NSEvent) -> Bool {
        guard let window = event.window, window.hasOpenPopover, window.firstResponder is NSTableView
        else { return false }
        return event.modifierFlags.isDisjoint(with: [.command, .control]) && !event.isGlobeShortcut
            && event.keyCode != 48 && event.keyCode != 53
    }

    /// Whether Space should press the focused control, such as a button reached with Tab. That
    /// needs the system's keyboard navigation. SwiftUI uses several kinds of views for controls,
    /// so this rules out what has the focus otherwise: the window or the segment list.
    static func isControlFocused(_ responder: NSResponder?, keyboardNavigation: Bool) -> Bool {
        guard keyboardNavigation, let responder else { return false }
        return !(responder is NSWindow || responder is NSTableView)
    }
}

extension NSWindow {
    /// Whether this is the app's own window, not a panel or an alert. A window that is minimized or
    /// hidden can't become main, but still counts.
    var isEditorWindow: Bool { styleMask.contains(.miniaturizable) }

    /// Tooltips are panels too, but can't become key.
    var hasOpenPopover: Bool { childWindows?.contains { $0 is NSPanel && $0.canBecomeKey } == true }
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
