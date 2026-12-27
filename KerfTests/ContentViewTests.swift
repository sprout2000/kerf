import AppKit
import Testing
@testable import Kerf

@MainActor
struct ContentViewTests {
    enum Presentation: CaseIterable { case exportOptions, error, exportResult }

    /// The window shows only one at a time. What comes while another is open must not get lost.
    @Test(arguments: Presentation.allCases)
    func errorsAndResultsWaitUntilTheWindowIsFree(first: Presentation) async throws {
        let source = try await TestVideo.make(seconds: 1)
        defer { try? FileManager.default.removeItem(at: source) }
        let model = EditorModel()
        await model.load(source)
        let (window, _) = makeWindow(showing: ContentView().environmentObject(model), width: 1000, height: 650)
        window.orderFront(nil)
        defer { window.close() }

        func present(_ presentation: Presentation) async {
            switch presentation {
            case .exportOptions: model.isExportSheetPresented = true
            case .error: await model.load(URL(fileURLWithPath: "/missing/video.mov"))
            case .exportResult: model.exportResult = .finished([source])
            }
        }
        await present(first)
        try await wait(for: "\(first)") { window.attachedSheet != nil }
        let others = [Presentation.error, .exportResult].filter { $0 != first }
        let open = window.attachedSheet
        for other in others { await present(other) }
        // The window has to notice them before the first one is closed.
        try await Task.sleep(for: .milliseconds(300))
        #expect(window.attachedSheet === open)
        let error = try #require(model.errorMessage)
        func text(of alert: Presentation) -> String { alert == .error ? error : source.lastPathComponent }

        if first == .exportOptions {
            model.isExportSheetPresented = false
        } else {
            try close(window.attachedSheet, showing: text(of: first))
        }
        // Which of them comes first is up to the system.
        var remaining = Set(others.map(text))
        while !remaining.isEmpty {
            var shown: String?
            try await wait(for: "\(remaining)") {
                shown = remaining.first { texts(in: window.attachedSheet).contains($0) }
                return shown != nil
            }
            let text = try #require(shown)
            try close(window.attachedSheet, showing: text)
            remaining.remove(text)
        }
        try await wait(for: "the end") { window.attachedSheet == nil }
        #expect(model.errorMessage == nil)
        #expect(model.exportResult == nil)
    }

    private func texts(in alert: NSWindow?) -> [String] {
        (alert?.contentView).map(subviews)?.compactMap { ($0 as? NSTextField)?.stringValue } ?? []
    }

    private func close(_ alert: NSWindow?, showing text: String) throws {
        #expect(texts(in: alert).contains(text))
        let buttons = try subviews(under: #require(alert?.contentView)).compactMap { $0 as? NSButton }
        let title = String(localized: "OK")
        try #require(buttons.first { $0.title == title }).performClick(nil)
    }

    /// One that opens while the mouse button is held. It may name segments by their numbers.
    @Test(.timeLimit(.minutes(1)), arguments: ["Delete segment", "Split segment at playhead", "New segment at playhead",
                                               "Include in export", "Start", "End"], [false, true])
    func buttonsDoNotEditBehindAMessage(name: String, showsMessage: Bool) async throws {
        let source = try await TestVideo.make(seconds: 2)
        defer { try? FileManager.default.removeItem(at: source) }
        let model = EditorModel()
        model.beep = {}
        try #require(await model.load(source))
        model.segments = [Segment(start: 0.1, end: 1.5, colorIndex: 0)]
        model.selectedSegmentID = model.segments[0].id
        model.seek(to: 0.5)
        let (window, view) = makeWindow(showing: ContentView().environmentObject(model), width: 1000, height: 650)
        window.orderFront(nil)
        defer { window.close() }
        view.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(300))

        let title = Bundle.main.localizedString(forKey: name, value: nil, table: nil)
        let roots = [view] + subviews(under: view)
        let elements = roots.flatMap { [$0 as NSObject] + accessibilityDescendants(of: $0) }
        let element = try #require(elements.first { element in
            ["accessibilityLabel", "accessibilityTitle"].contains { key in
                element.responds(to: Selector((key))) && element.value(forKey: key) as? String == title
            }
        }, "\(title)")
        let frame = try #require(element.value(forKey: "accessibilityFrame") as? NSRect)
        let point = window.convertPoint(fromScreen: NSPoint(x: frame.midX, y: frame.midY))

        let before = model.segments
        NSApp.postEvent(try mouseEvent(.leftMouseDown, at: point, in: window), atStart: false)
        try await Task.sleep(for: .milliseconds(200))
        #expect(model.segments == before, "Edited by pressing")
        if showsMessage {
            // As when a file that takes long to open turns out to be damaged.
            await model.load(URL(fileURLWithPath: "/missing/video.mov"))
            try #require(model.errorMessage != nil)
            try await wait(for: "the message") { window.attachedSheet != nil }
            try await Task.sleep(for: .milliseconds(300))
        }
        NSApp.postEvent(try mouseEvent(.leftMouseUp, at: point, in: window), atStart: false)
        try await Task.sleep(for: .milliseconds(300))
        #expect((model.segments != before) == !showsMessage)
        if let sheet = window.attachedSheet { window.endSheet(sheet) }
    }
}
