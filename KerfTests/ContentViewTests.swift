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
        for other in others { await present(other) }
        let error = try #require(model.errorMessage)

        if first == .exportOptions {
            model.isExportSheetPresented = false
        } else {
            try close(window.attachedSheet, showing: first == .error ? error : source.lastPathComponent)
        }
        // Which of them comes first is up to the system.
        var remaining = Set(others.map { $0 == .error ? error : source.lastPathComponent })
        while !remaining.isEmpty {
            var shown: String?
            try await wait(for: "\(remaining)") {
                shown = remaining.first { texts(in: window.attachedSheet).contains($0) }
                return shown != nil
            }
            try close(window.attachedSheet, showing: #require(shown))
            remaining.remove(try #require(shown))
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
        try #require(buttons.first { $0.title == "OK" }).performClick(nil)
    }
}
