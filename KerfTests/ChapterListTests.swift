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

    /// FFmpeg only writes the first 255 chapters, so it isn't known where the last of those ends.
    @Test func theLastChapterOfAFullListIsOnlyShownFromItsStart() {
        let full = ChapterList(chapters: (0..<255).map { chapter("\($0)", Double($0)) })
        #expect(full.shown(in: [range(270, 290)]).chapters.isEmpty)
        // Its time is rounded.
        #expect(full.shown(in: [range(254.000_1, 290)]).chapters == [chapter("254", 0)])
        #expect(full.shown(in: [range(254, 270), range(270, 290)]).chapters == [chapter("254", 0)])
        #expect(full.shown(in: [range(253.5, 290)]).chapters == [chapter("253", 0), chapter("254", 0.5)])
        let shorter = ChapterList(chapters: Array(full.chapters.dropLast()))
        #expect(shorter.shown(in: [range(270, 290)]).chapters == [chapter("253", 0)])
    }

    /// FFmpeg reads the number of chapters from a single byte.
    @Test func anExportListsAtMost255Chapters() {
        let list = ChapterList(chapters: (0..<200).map { chapter("\($0)", Double($0)) })
        let shown = list.shown(in: [range(0, 200), range(0, 200)])
        #expect(shown.chapters.count == 255)
        #expect(shown.chapters.last == chapter("54", 254))
    }

    /// Otherwise the chapter before would seem to go on.
    @Test func partsWithoutAKnownChapterHaveNoTitle() {
        let full = ChapterList(chapters: (0..<255).map { chapter("\($0)", Double($0)) })
        #expect(full.shown(in: [range(0, 1), range(270, 290), range(300, 310), range(0, 1)]).chapters
            == [chapter("0", 0), chapter("", 1), chapter("0", 31)])
        #expect(full.shown(in: [range(254, 255), range(400, 410)]).chapters == [chapter("254", 0), chapter("", 1)])
        let late = ChapterList(chapters: [chapter("One", 3)])
        #expect(late.shown(in: [range(3, 4), range(0, 1), range(2, 4)]).chapters
            == [chapter("One", 0), chapter("", 1), chapter("One", 3)])
    }
}
