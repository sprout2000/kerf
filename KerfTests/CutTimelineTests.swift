import AppKit
import SwiftUI
import Testing
@testable import Kerf

struct CutTimelineTests {
    @Test func rulerNeverGrabsAHandle() {
        // Right after opening a video, the playhead sits on the segment's start.
        #expect(CutTimeline.handle(at: CGPoint(x: 10, y: 3), startX: 10, endX: 500) == nil)
        #expect(CutTimeline.handle(at: CGPoint(x: 500, y: 13), startX: 10, endX: 500) == nil)
    }

    @Test func bandGrabsTheNearestHandle() {
        #expect(CutTimeline.handle(at: CGPoint(x: 14, y: 40), startX: 10, endX: 500) == .start)
        #expect(CutTimeline.handle(at: CGPoint(x: 496, y: 40), startX: 10, endX: 500) == .end)
        #expect(CutTimeline.handle(at: CGPoint(x: 250, y: 40), startX: 10, endX: 500) == nil)
    }

    @Test func aShakyClickOnAHandleLeavesTheEdgeAlone() {
        var drag = CutTimeline.EdgeDrag(edge: .start, start: 100, end: 200, startPointerTime: 99, duration: 1000)
        #expect(drag.newTime(pointerTime: 99, translation: 0) == nil)
        #expect(drag.newTime(pointerTime: 106, translation: 1) == nil)
        #expect(drag.newTime(pointerTime: 85, translation: -2) == nil)
    }

    @Test func aHandleDragFollowsThePointerEvenBackToItsStart() {
        var drag = CutTimeline.EdgeDrag(edge: .end, start: 0, end: 100, startPointerTime: 99, duration: 1000)
        #expect(drag.newTime(pointerTime: 120, translation: 3) == 121)
        #expect(drag.newTime(pointerTime: 106, translation: 1) == 107)
    }

    /// Whichever half is grabbed, a segment too narrow to tell its handles apart gets longer.
    @Test(arguments: [CutTimeline.Edge.start, .end])
    func overlappingHandlesAreDraggedOutwards(nearest: CutTimeline.Edge) {
        var right = CutTimeline.EdgeDrag(edge: nearest, handlesOverlap: true, start: 100, end: 101, startPointerTime: 100, duration: 1000)
        #expect(right.newTime(pointerTime: 110, translation: 2) == nil)
        #expect(right.edge == nearest)
        #expect(right.newTime(pointerTime: 130, translation: 5) == 131)
        #expect(right.edge == .end)
        // Going back doesn't switch to the other edge.
        #expect(right.newTime(pointerTime: 70, translation: -5) == 71)
        #expect(right.edge == .end)

        var left = CutTimeline.EdgeDrag(edge: nearest, handlesOverlap: true, start: 100, end: 101, startPointerTime: 100, duration: 1000)
        #expect(left.newTime(pointerTime: 70, translation: -5) == 70)
        #expect(left.edge == .start)
    }

    @Test(arguments: [CutTimeline.Edge.start, .end])
    func overlappingHandlesAtAnEndOfTheVideoCanBeDraggedAwayFromIt(nearest: CutTimeline.Edge) {
        var last = CutTimeline.EdgeDrag(edge: nearest, handlesOverlap: true, start: 990, end: 1000,
                                        startPointerTime: 990, duration: 1000)
        #expect(last.newTime(pointerTime: 995, translation: 5) == 995)
        #expect(last.edge == .start)

        var first = CutTimeline.EdgeDrag(edge: nearest, handlesOverlap: true, start: 0, end: 10,
                                         startPointerTime: 10, duration: 1000)
        #expect(first.newTime(pointerTime: 5, translation: -5) == 5)
        #expect(first.edge == .end)
    }

    @Test func separateHandlesCanBeDraggedInwards() {
        var drag = CutTimeline.EdgeDrag(edge: .start, start: 100, end: 200, startPointerTime: 100, duration: 1000)
        #expect(drag.newTime(pointerTime: 130, translation: 5) == 130)
        #expect(drag.edge == .start)
    }

    @MainActor @Test func theControlBarFitsTheSmallestWindow() {
        let available = EditorView.minimumWidth - EditorView.sidebarWidth - 1 - EditorView.controlBarPadding * 2
        let bar = NSHostingController(rootView: ControlBar().environmentObject(EditorModel()))
        let size = bar.sizeThatFits(in: CGSize(width: available, height: 100))
        #expect(size.width <= available, "\(size.width) of \(available)")
    }

    private func clicked(_ x: CGFloat, _ spans: [(id: String, startX: CGFloat, endX: CGFloat)],
                         y: CGFloat = 40, selected: String? = nil, onHandle: Bool = false) -> String? {
        CutTimeline.clickedSegment(at: CGPoint(x: x, y: y), in: spans, selected: selected, onHandle: onHandle)
    }

    @Test func shortSegmentsCanBeClicked() {
        // Far narrower than a pixel, inside a longer segment.
        let spans = [(id: "long", startX: CGFloat(10), endX: CGFloat(500)), (id: "short", startX: 200, endX: 200.1)]
        #expect(clicked(203, spans) == "short")
        #expect(clicked(197, spans) == "short")
        #expect(clicked(210, spans) == "long")
        #expect(clicked(505, spans) == nil)
    }

    @Test func theNearestOfSeveralShortSegmentsIsClicked() {
        let spans = [(id: "a", startX: CGFloat(100), endX: CGFloat(102)), (id: "b", startX: 105, endX: 107)]
        #expect(clicked(102, spans) == "a")
        #expect(clicked(105, spans) == "b")
    }

    /// Such as after adding a segment right after opening a video.
    @Test(arguments: [CGFloat(500), 14])
    func ofSegmentsWithTheSameRangeTheSelectedOneIsClicked(endX: CGFloat) {
        let spans = [(id: "a", startX: CGFloat(10), endX: endX), (id: "b", startX: 10, endX: endX)]
        #expect(clicked(12, spans, selected: "a") == "a")
        #expect(clicked(12, spans, selected: "b") == "b")
        #expect(clicked(12, spans) == "a")
    }

    /// Less than a pixel apart, such as after trimming one by a few frames.
    @Test(arguments: [CGFloat(500), 14])
    func ofSegmentsThatLookTheSameTheSelectedOneIsClicked(endX: CGFloat) {
        let spans = [(id: "a", startX: CGFloat(10), endX: endX), (id: "b", startX: 10, endX: endX - 0.5)]
        #expect(clicked(11, spans, selected: "a") == "a")
        #expect(clicked(11, spans, selected: "b") == "b")
        #expect(clicked(11, spans + [(id: "c", startX: 10, endX: endX - 2)], selected: "a") == "c")
    }

    /// Two segments of a few seconds in a video of hours.
    @Test(arguments: [false, true])
    func veryShortSegmentsSideBySideCanBothBeClicked(onHandle: Bool) {
        let spans = [(id: "a", startX: CGFloat(100), endX: CGFloat(100.4)), (id: "b", startX: 100.4, endX: 100.8)]
        #expect(clicked(102, spans, selected: "a", onHandle: onHandle) == "b")
        #expect(clicked(98, spans, selected: "b", onHandle: onHandle) == "a")
        #expect(clicked(98, spans, selected: "a", onHandle: onHandle) == "a")
    }

    @Test func theSelectedSegmentDoesNotHideANarrowerOne() {
        let spans = [(id: "long", startX: CGFloat(10), endX: CGFloat(500)), (id: "inner", startX: 100, endX: 200)]
        #expect(clicked(150, spans, selected: "long") == "inner")
    }

    @Test func clicksOnTheRulerSelectNothing() {
        let spans = [(id: "long", startX: CGFloat(10), endX: CGFloat(500)), (id: "short", startX: 200, endX: 201)]
        #expect(clicked(100, spans, y: 13) == nil)
        #expect(clicked(200, spans, y: 3) == nil)
        #expect(clicked(100, spans, y: 14) == "long")
    }

    @Test func movingInAnyDirectionEndsAClick() {
        #expect(CutTimeline.isClick(CGSize(width: 1, height: -2)))
        #expect(!CutTimeline.isClick(CGSize(width: 3, height: 0)))
        #expect(!CutTimeline.isClick(CGSize(width: 0, height: 50)))
        #expect(!CutTimeline.isClick(CGSize(width: 0, height: -3)))
    }

    @Test func aHandleOnlyYieldsToAShortSegment() {
        let selected = (id: "selected", startX: CGFloat(10), endX: CGFloat(200))
        #expect(clicked(203, [selected, (id: "short", startX: 200, endX: 206)],
                        selected: "selected", onHandle: true) == "short")
        #expect(clicked(203, [selected, (id: "long", startX: 200, endX: 400)],
                        selected: "selected", onHandle: true) == nil)
        #expect(clicked(203, [selected, (id: "long", startX: 200, endX: 400)]) == "long")
    }

    @Test func aHandleYieldsToASegmentItsHandlesHide() {
        // The handles of the selected one reach from 93 to 109.
        let selected = (id: "selected", startX: CGFloat(100), endX: CGFloat(102))
        let around = [selected, (id: "around", startX: 94, endX: 108)]
        #expect(clicked(95, around, selected: "selected", onHandle: true) == "around")
        #expect(clicked(107, around, selected: "selected", onHandle: true) == "around")
        #expect(clicked(101, around, selected: "selected", onHandle: true) == "selected")

        // There is room to the right, but a third segment covers it.
        let covered = [selected, (id: "covered", startX: 94, endX: 122), (id: "third", startX: 106, endX: 124)]
        #expect(clicked(95, covered, selected: "selected", onHandle: true) == "covered")

        let wide = [selected, (id: "wide", startX: 94, endX: 118)]
        #expect(clicked(95, wide, selected: "selected", onHandle: true) == nil)
        #expect(clicked(112, wide, selected: "selected") == "wide")
    }

    @Test func aHandleDoesNotYieldToASegmentWithRoomBetweenTheHandles() {
        let selected = (id: "selected", startX: CGFloat(100), endX: CGFloat(200))
        #expect(clicked(104, [selected, (id: "inner", startX: 101, endX: 150)],
                        selected: "selected", onHandle: true) == nil)
        #expect(clicked(104, [selected, (id: "hidden", startX: 95, endX: 111)],
                        selected: "selected", onHandle: true) == "hidden")
    }

    /// VoiceOver sees only what the view exposes, not the drawing.
    @MainActor @Test func voiceOverCanMoveThePlayheadAndSelectSegments() async throws {
        let source = try await TestVideo.make(seconds: 3, keyframeInterval: 15)
        defer { try? FileManager.default.removeItem(at: source) }
        let model = EditorModel()
        await model.load(source)
        model.seek(to: 1.5)
        model.splitSelectedSegment()
        try #require(model.segments.count == 2)
        model.selectSegment(model.segments[0].id, seek: true)

        let view = NSHostingView(rootView: CutTimeline().environmentObject(model))
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 800, height: 66),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = view
        view.layoutSubtreeIfNeeded()

        let elements = descendants(of: view)
        func value(_ key: String, of element: NSObject) -> Any? { element.value(forKey: key) }
        func withRole(_ role: NSAccessibility.Role) -> [NSObject] {
            elements.filter { value("accessibilityRole", of: $0) as? String == role.rawValue }
        }

        let playhead = try #require(withRole(.slider).first)
        #expect(value("accessibilityValueDescription", of: playhead) as? String == TimeFormat.spoken(0))
        _ = playhead.perform(#selector(NSAccessibilityProtocol.accessibilityPerformIncrement))
        #expect(model.currentTime == 1)
        _ = playhead.perform(#selector(NSAccessibilityProtocol.accessibilityPerformDecrement))
        #expect(model.currentTime == 0)

        let segments = withRole(.button)
        try #require(segments.count == 2)
        #expect(segments.map { value("isAccessibilitySelected", of: $0) as? Bool } == [true, false])
        for (element, segment) in zip(segments, model.segments) {
            let range = try #require(value("accessibilityValue", of: element) as? String)
            #expect(range.contains(TimeFormat.spoken(segment.start)))
            #expect(range.contains(TimeFormat.spoken(segment.end)))
        }
        _ = segments[1].perform(#selector(NSAccessibilityProtocol.accessibilityPerformPress))
        #expect(model.selectedSegmentID == model.segments[1].id)
        #expect(model.currentTime == model.segments[1].start)
    }

    /// SwiftUI's elements don't declare the accessibility protocols, only their methods.
    @MainActor private func descendants(of element: NSObject) -> [NSObject] {
        (element.value(forKey: "accessibilityChildren") as? [NSObject] ?? [])
            .flatMap { [$0] + descendants(of: $0) }
    }
}
