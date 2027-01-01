import AppKit
import SwiftUI
import Testing
@testable import Kerf

@MainActor
struct SegmentListViewTests {
    private func showList(of model: EditorModel) throws -> (window: NSWindow, table: NSTableView) {
        let (window, view) = makeWindow(showing: SegmentListView().environmentObject(model), width: 300, height: 400)
        // The list isn't updated while its window is hidden.
        window.orderFront(nil)
        view.layoutSubtreeIfNeeded()
        return (window, try #require(subviews(under: view).compactMap { $0 as? NSTableView }.first))
    }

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

        let (window, table) = try showList(of: model)
        defer { window.close() }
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
        let moved = try #require(model.selectedIndex)
        try #require(moved != 20)
        try await wait(for: "scroll to the moved row") { isVisible(moved) }
    }

    /// The list keeps the focus, such as during an export. Afterwards, Delete would remove another segment.
    @Test(arguments: [false, true]) func arrowsDoNotSelectBehindAMessage(showsMessage: Bool) async throws {
        let source = try await TestVideo.make(seconds: 2)
        defer { try? FileManager.default.removeItem(at: source) }
        let model = EditorModel()
        await model.load(source)
        model.seek(to: 1)
        model.splitSelectedSegment()
        model.selectSegment(model.segments[0].id, seek: true)
        let (window, table) = try showList(of: model)
        defer { window.close() }
        try await wait(for: "the selection") { table.selectedRow == 0 }
        if showsMessage { model.exportResult = .finished([source]) }
        window.makeFirstResponder(table)
        let down = try #require(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [.function, .numericPad], timestamp: 0,
            windowNumber: window.windowNumber, context: nil, characters: "\u{F701}",
            charactersIgnoringModifiers: "\u{F701}", isARepeat: false, keyCode: 125))
        table.keyDown(with: down)
        try await Task.sleep(for: .milliseconds(300))
        #expect(model.selectedIndex == (showsMessage ? 0 : 1))
        #expect((model.currentTime == 0) == showsMessage)
        // What the list shows is right again, too.
        model.exportResult = nil
        try await wait(for: "the list") { table.selectedRow == model.selectedIndex }
    }

    /// Everywhere but on the checkbox, even if the segment is selected already.
    @Test(.timeLimit(.minutes(1))) func clickingARowMovesToTheStart() async throws {
        let source = try await TestVideo.make(seconds: 2)
        defer { try? FileManager.default.removeItem(at: source) }
        let model = EditorModel()
        await model.load(source)
        let (window, table) = try showList(of: model)
        defer { window.close() }
        let row = table.convert(table.rect(ofRow: 0), to: nil)

        var ignored: [CGPoint] = [], checkbox: [CGPoint] = []
        // The list itself has margins on both sides, mostly outside of the selection's color.
        let points = stride(from: row.minX + 17, to: row.maxX - 16, by: 6).map { CGPoint(x: $0, y: row.midY) }
            + [row.minY + 1, row.maxY - 1].map { CGPoint(x: row.midX, y: $0) }
        for point in points {
            model.seek(to: 1)
            model.segments[0].isEnabled = true
            // Both in the queue: the table itself waits for the button to be released.
            NSApp.postEvent(try mouseEvent(.leftMouseDown, at: point, in: window), atStart: false)
            NSApp.postEvent(try mouseEvent(.leftMouseUp, at: point, in: window), atStart: false)
            for _ in 0..<20 where model.segments[0].isEnabled && model.currentTime != 0 {
                try await Task.sleep(for: .milliseconds(2))
            }
            if !model.segments[0].isEnabled { checkbox.append(point) } else if model.currentTime != 0 { ignored.append(point) }
        }
        #expect(ignored == [], "row \(row), checkbox \(checkbox)")
        #expect(!checkbox.isEmpty)
    }

    /// With Command, a click takes the selection away.
    @Test(.timeLimit(.minutes(1))) func deselectingARowDoesNotSeek() async throws {
        let source = try await TestVideo.make(seconds: 2)
        defer { try? FileManager.default.removeItem(at: source) }
        let model = EditorModel()
        await model.load(source)
        try #require(model.selectedSegmentID != nil)
        let (window, table) = try showList(of: model)
        defer { window.close() }
        model.seek(to: 1)
        let row = table.convert(table.rect(ofRow: 0), to: nil)
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            NSApp.postEvent(try mouseEvent(type, at: CGPoint(x: row.midX, y: row.midY), in: window, modifiers: .command),
                            atStart: false)
        }
        try await wait(for: "deselecting") { model.selectedSegmentID == nil }
        try await Task.sleep(for: .milliseconds(300))
        #expect(model.currentTime == 1)
    }

    /// All rows start with "#", but typing it isn't meant for them.
    @Test(.timeLimit(.minutes(1))) func typingDoesNotSelectARow() async throws {
        let source = try await TestVideo.make(seconds: 2)
        defer { try? FileManager.default.removeItem(at: source) }
        let model = EditorModel()
        await model.load(source)
        model.seek(to: 1)
        model.splitSelectedSegment()
        model.selectSegment(model.segments[0].id, seek: false)
        model.seek(to: 0.5)
        let (window, table) = try showList(of: model)
        defer { window.close() }
        try #require(table.numberOfRows == 2 && window.makeFirstResponder(table))
        for text in ["#", "#", "2"] {
            table.keyDown(with: try #require(NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: window.windowNumber, context: nil, characters: text, charactersIgnoringModifiers: text,
                isARepeat: false, keyCode: 42)))
            try await Task.sleep(for: .milliseconds(300))
        }
        #expect(model.selectedIndex == 0)
        #expect(model.currentTime == 0.5)
    }

    @Test func voiceOverReadsTimesInWords() async throws {
        let source = try await TestVideo.make(seconds: 3)
        defer { try? FileManager.default.removeItem(at: source) }
        let model = EditorModel()
        await model.load(source)
        model.seek(to: 1.25)
        model.setStart()
        let segment = try #require(model.segments.first)
        try #require(segment.start == 1.25)

        let (window, table) = try showList(of: model)
        defer { window.close() }

        // The table's elements don't lead to the content of its rows.
        let spoken = accessibilityTexts(in: try #require(window.contentView))
            + subviews(under: table).flatMap { accessibilityTexts(in: $0) }
        let length = TimeFormat.spoken(segment.duration)
        #expect(spoken.contains(length), "\(spoken)")
        #expect(spoken.contains { $0.contains(length) && $0 != length }, "The total: \(spoken)")
        #expect(spoken.contains { $0.contains(TimeFormat.spoken(segment.start))
            && $0.contains(TimeFormat.spoken(segment.end)) }, "\(spoken)")
        #expect(!spoken.contains { $0.contains("00:") }, "\(spoken)")
    }
}
