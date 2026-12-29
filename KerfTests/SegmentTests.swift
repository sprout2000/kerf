import Foundation
import Testing
@testable import Kerf

struct TimeFormatTests {
    @Test func formatsZero() {
        #expect(TimeFormat.string(0) == "00:00:00.000")
    }

    @Test func formatsHoursMinutesSecondsAndMilliseconds() {
        #expect(TimeFormat.string(3723.456) == "01:02:03.456")
    }

    @Test func roundsToNearestMillisecond() {
        #expect(TimeFormat.string(1.9996) == "00:00:02.000")
    }

    @Test func clampsNegativeValuesToZero() {
        #expect(TimeFormat.string(-5) == "00:00:00.000")
    }

    @Test func showsPlaceholderForNonFiniteValues() {
        #expect(TimeFormat.string(.nan) == "--:--:--.---")
        #expect(TimeFormat.string(.infinity) == "--:--:--.---")
    }

    @Test func spokenTimesUseWords() {
        let english = Locale(identifier: "en_US")
        #expect(TimeFormat.spoken(0, locale: english) == "0 seconds")
        #expect(TimeFormat.spoken(3725.256, locale: english) == "1 hour, 2 minutes, 5.256 seconds")
        #expect(TimeFormat.spoken(59.9999, locale: english) == "1 minute")
        // A frame at 240 fps apart.
        #expect(TimeFormat.spoken(1, locale: english) != TimeFormat.spoken(1 + 1.0 / 240, locale: english))
        #expect(TimeFormat.spoken(.nan, locale: english) == "")
        // Halves are rounded like those on screen, as at 240 fps.
        #expect(TimeFormat.string(0.0125) == "00:00:00.013")
        #expect(TimeFormat.spoken(0.0125, locale: english) == "0.013 seconds")
        #expect(TimeFormat.string(0.2875) == "00:00:00.288")
        #expect(TimeFormat.spoken(0.2875, locale: english) == "0.288 seconds")
    }

    @Test func theShortestSpokenTimeIsNotZero() {
        let zero = TimeFormat.spoken(0)
        #expect(TimeFormat.spoken(TimeFormat.shortestSpoken * 1.01) != zero)
        #expect(TimeFormat.spoken(TimeFormat.shortestSpoken * 0.99) == zero)
    }

    @Test func fileStampHasNoColons() {
        let stamp = TimeFormat.fileStamp(3723.456)
        #expect(stamp == "01.02.03.456")
        #expect(!stamp.contains(":"))
    }
}

struct SegmentTests {
    @Test func durationIsEndMinusStart() {
        let segment = Segment(start: 1.5, end: 4, colorIndex: 0)
        #expect(segment.duration == 2.5)
    }

    @Test func durationIsNeverNegative() {
        let segment = Segment(start: 4, end: 1, colorIndex: 0)
        #expect(segment.duration == 0)
    }

    @Test func containsIncludesBothEdges() {
        let segment = Segment(start: 1, end: 2, colorIndex: 0)
        #expect(segment.contains(1))
        #expect(segment.contains(1.5))
        #expect(segment.contains(2))
        #expect(!segment.contains(0.999))
        #expect(!segment.contains(2.001))
    }

    @Test func colorsCycleThroughPalette() {
        let count = Segment.palette.count
        let first = Segment(start: 0, end: 1, colorIndex: 0)
        let wrapped = Segment(start: 0, end: 1, colorIndex: count)
        #expect(first.color == wrapped.color)
    }

    @Test func newSegmentsAreEnabledWithUniqueIDs() {
        let a = Segment(start: 0, end: 1, colorIndex: 0)
        let b = Segment(start: 0, end: 1, colorIndex: 0)
        #expect(a.isEnabled)
        #expect(a.id != b.id)
    }
}
