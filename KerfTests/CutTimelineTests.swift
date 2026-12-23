import CoreGraphics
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
}
