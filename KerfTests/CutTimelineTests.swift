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
        #expect(clicked(203, [selected, (id: "short", startX: 200, endX: 206)], onHandle: true) == "short")
        #expect(clicked(203, [selected, (id: "long", startX: 200, endX: 400)], onHandle: true) == nil)
        #expect(clicked(203, [selected, (id: "long", startX: 200, endX: 400)]) == "long")
    }
}
