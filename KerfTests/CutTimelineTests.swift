import CoreGraphics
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
        var drag = CutTimeline.EdgeDrag(edge: .start, edgeTime: 100, startPointerTime: 99)
        #expect(drag.newTime(pointerTime: 99, translation: 0) == nil)
        #expect(drag.newTime(pointerTime: 106, translation: 1) == nil)
        #expect(drag.newTime(pointerTime: 85, translation: -2) == nil)
    }

    @Test func aHandleDragFollowsThePointerEvenBackToItsStart() {
        var drag = CutTimeline.EdgeDrag(edge: .end, edgeTime: 100, startPointerTime: 99)
        #expect(drag.newTime(pointerTime: 120, translation: 3) == 121)
        #expect(drag.newTime(pointerTime: 106, translation: 1) == 107)
    }

    @MainActor @Test func theControlBarFitsTheSmallestWindow() {
        let available = EditorView.minimumWidth - EditorView.sidebarWidth - 1 - EditorView.controlBarPadding * 2
        let bar = NSHostingController(rootView: ControlBar().environmentObject(EditorModel()))
        let size = bar.sizeThatFits(in: CGSize(width: available, height: 100))
        #expect(size.width <= available, "\(size.width) of \(available)")
    }

    private func clicked(_ x: CGFloat, _ spans: [(id: String, startX: CGFloat, endX: CGFloat)],
                         onHandle: Bool = false) -> String? {
        CutTimeline.clickedSegment(at: x, in: spans, onHandle: onHandle)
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

    @Test func aHandleOnlyYieldsToAShortSegment() {
        let selected = (id: "selected", startX: CGFloat(10), endX: CGFloat(200))
        #expect(clicked(203, [selected, (id: "short", startX: 200, endX: 206)], onHandle: true) == "short")
        #expect(clicked(203, [selected, (id: "long", startX: 200, endX: 400)], onHandle: true) == nil)
        #expect(clicked(203, [selected, (id: "long", startX: 200, endX: 400)]) == "long")
    }
}
