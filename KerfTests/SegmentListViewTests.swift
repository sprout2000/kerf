import AppKit
import SwiftUI
import Testing
@testable import Kerf

@MainActor
struct SegmentListViewTests {
    @Test func theListScrollsToASegmentSelectedElsewhere() async throws {
        let source = try await TestVideo.make(seconds: 2)
        defer { try? FileManager.default.removeItem(at: source) }
        let model = EditorModel()
        await model.load(source)
        for i in 1..<20 {
            model.seek(to: Double(i) / 10)
            model.splitSelectedSegment()
        }
        model.selectSegment(model.segments[0].id, seek: false)

        let (window, view) = makeWindow(showing: SegmentListView().environmentObject(model), width: 300, height: 400)
        defer { window.close() }
        // The list isn't updated while its window is hidden.
        window.orderFront(nil)
        view.layoutSubtreeIfNeeded()

        let table = try #require(subviews(under: view).compactMap { $0 as? NSTableView }.first)
        try #require(table.numberOfRows == 20)
        func isVisible(_ row: Int) -> Bool { table.visibleRect.contains(table.rect(ofRow: row)) }
        #expect(isVisible(0) && !isVisible(19))

        model.selectSegment(model.segments[19].id, seek: false)
        try await wait(for: "scroll") { isVisible(19) }

        // Clicking it in the timeline again scrolls back to it.
        table.scrollRowToVisible(0)
        #expect(!isVisible(19))
        model.selectSegment(model.segments[19].id, seek: false)
        try await wait(for: "scroll back") { isVisible(19) }

        // The new half of a split segment has a new row.
        table.scrollRowToVisible(0)
        model.seek(to: 1.95)
        model.splitSelectedSegment()
        try #require(model.segments.count == 21)
        try await wait(for: "scroll to the new row") { table.numberOfRows == 21 && isVisible(20) }
    }
}
