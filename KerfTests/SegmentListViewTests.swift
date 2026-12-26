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

        // Its row moves up with its start.
        model.seek(to: 0)
        model.setStart()
        try #require(model.selectedIndex != 20)
        try await wait(for: "scroll to the moved row") { isVisible(model.selectedIndex ?? 20) }
    }

    /// Everywhere but on the checkbox, even if the segment is selected already.
    @Test(.timeLimit(.minutes(1))) func clickingARowMovesToTheStart() async throws {
        let source = try await TestVideo.make(seconds: 2)
        defer { try? FileManager.default.removeItem(at: source) }
        let model = EditorModel()
        await model.load(source)
        let (window, view) = makeWindow(showing: SegmentListView().environmentObject(model), width: 300, height: 400)
        defer { window.close() }
        window.orderFront(nil)
        view.layoutSubtreeIfNeeded()
        let table = try #require(subviews(under: view).compactMap { $0 as? NSTableView }.first)
        let row = table.convert(table.rect(ofRow: 0), to: nil)

        var ignored: [CGPoint] = [], checkbox: [CGPoint] = []
        // The list itself has margins on both sides, mostly outside of the selection's color.
        let points = stride(from: row.minX + 17, to: row.maxX - 16, by: 6).map { CGPoint(x: $0, y: row.midY) }
            + [row.minY + 1, row.maxY - 1].map { CGPoint(x: row.midX, y: $0) }
        for point in points {
            model.seek(to: 1)
            model.segments[0].isEnabled = true
            func event(_ type: NSEvent.EventType) throws -> NSEvent {
                try #require(NSEvent.mouseEvent(
                    with: type, location: point, modifierFlags: [],
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
                    eventNumber: 0, clickCount: 1, pressure: 1))
            }
            // Both in the queue: the table itself waits for the button to be released.
            NSApp.postEvent(try event(.leftMouseDown), atStart: false)
            NSApp.postEvent(try event(.leftMouseUp), atStart: false)
            try await Task.sleep(for: .milliseconds(40))
            if !model.segments[0].isEnabled { checkbox.append(point) } else if model.currentTime != 0 { ignored.append(point) }
        }
        #expect(ignored == [], "row \(row), checkbox \(checkbox)")
        #expect(!checkbox.isEmpty)
    }
}
