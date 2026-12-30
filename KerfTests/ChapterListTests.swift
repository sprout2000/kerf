import CoreMedia
import Foundation
import Testing
@testable import Kerf

/// `start` is in seconds.
func chapter(_ title: String, _ start: Double) -> ChapterList.Chapter {
    .init(start: CMTime(seconds: start, preferredTimescale: 10_000_000), title: Data(title.utf8))
}

struct ChapterListTests {
    private let list = ChapterList(chapters: [chapter("One", 0), chapter("Two", 2), chapter("Three", 4)])

    @Test func aListIsReadAsItWasWritten() {
        #expect(ChapterList(list.data) == list)
        // Version 0 has no unused bytes after the flags.
        #expect(ChapterList(Data([0, 0, 0, 0]) + list.data.dropFirst(8)) == list)
    }

    @Test func damagedListsAreNotRead() {
        for count in 0..<list.data.count { #expect(ChapterList(list.data.prefix(count)) == nil) }
        let impossibleTime = Data([1, 0, 0, 0, 0, 0, 0, 0, 1]) + Data(repeating: 0xFF, count: 8) + Data([0])
        #expect(ChapterList(impossibleTime) == nil)
    }

    @Test func thereCanBeManyChapters() {
        let many = ChapterList(chapters: (0..<300).map { chapter("\($0)", Double($0)) })
        #expect(ChapterList(many.data) == many)
    }

    /// The times in the list are rounded, those of frames aren't.
    @Test(arguments: [1.999_9, 2.000_1])
    func aCutBetweenChaptersAddsNone(start: Double) {
        let list = ChapterList(chapters: [chapter("One", 0), chapter("Two", start)])
        #expect(list.shown(in: [range(0, 2)]).chapters == [chapter("One", 0)])
        #expect(list.shown(in: [range(2, 4)]).chapters == [chapter("Two", 0)])
        #expect(list.shown(in: [range(0, 2), range(2, 4)]).chapters == [chapter("One", 0), chapter("Two", 2)])
    }

    @Test func theTimesFitTheShownRanges() {
        #expect(list.shown(in: [range(0, 6)]) == list)
        // Splitting changes nothing.
        #expect(list.shown(in: [range(0, 1), range(1, 3), range(3, 6)]) == list)
        #expect(list.shown(in: [range(1, 3)]).chapters == [chapter("One", 0), chapter("Two", 1)])
        #expect(list.shown(in: [range(2, 4)]).chapters == [chapter("Two", 0)])
        #expect(list.shown(in: [range(0, 1), range(4.5, 5), range(1, 2.5)]).chapters
            == [chapter("One", 0), chapter("Three", 1), chapter("One", 1.5), chapter("Two", 2.5)])
    }

    @Test func nothingIsShownBeforeTheFirstChapter() {
        let late = ChapterList(chapters: [chapter("One", 3)])
        #expect(late.shown(in: [range(0, 2)]).chapters.isEmpty)
        #expect(late.shown(in: [range(1, 4)]).chapters == [chapter("One", 2)])
    }
}
