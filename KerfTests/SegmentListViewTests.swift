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

        let view = NSHostingView(rootView: SegmentListView().environmentObject(model))
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 300, height: 400),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = view
        // The list isn't updated while its window is hidden.
        window.orderFront(nil)
        view.layoutSubtreeIfNeeded()

        func tables(in view: NSView) -> [NSTableView] {
            (view as? NSTableView).map { [$0] } ?? view.subviews.flatMap(tables)
        }
        let table = try #require(tables(in: view).first)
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
