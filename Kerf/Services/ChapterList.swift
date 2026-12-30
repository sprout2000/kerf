import CoreMedia

/// The chapters of an MP4 or MOV file as the `chpl` box lists them, which FFmpeg and other tools write, often next to
/// a chapter track. The system copies it without changing the times, and only to the same kind of file. It doesn't
/// read it itself.
struct ChapterList: Equatable {
    struct Chapter: Equatable {
        var start: CMTime
        /// UTF-8.
        var title: Data
    }
    var chapters: [Chapter]

    /// In hundreds of nanoseconds.
    private static let timescale: CMTimeScale = 10_000_000
    /// FFmpeg doesn't write more, and reads only one byte of the number.
    private static let maximumCount = 255

    init(chapters: [Chapter]) { self.chapters = chapters }

    /// Nil if it's damaged.
    init?(_ data: Data) {
        var rest = data[...]
        func take(_ count: Int) -> Data? {
            guard rest.count >= count else { return nil }
            defer { rest = rest.dropFirst(count) }
            return rest.prefix(count)
        }
        // The version and three bytes of flags. Since version 1, there's an unused byte, and the number is longer.
        guard let version = take(4)?.first, version == 0 || take(1) != nil,
              let count = take(version == 0 ? 1 : 4).map(MovieBox.number) else { return nil }
        chapters = []
        for _ in 0..<count {
            guard let start = take(8).flatMap({ CMTimeValue(exactly: MovieBox.number($0)) }),
                  let length = take(1)?.first, let title = take(Int(length)) else { return nil }
            chapters.append(Chapter(start: CMTime(value: start, timescale: Self.timescale), title: Data(title)))
        }
    }

    var data: Data {
        func bytes(_ number: some FixedWidthInteger) -> Data { withUnsafeBytes(of: number.bigEndian) { Data($0) } }
        return chapters.reduce(into: Data([1, 0, 0, 0, 0]) + bytes(UInt32(chapters.count))) { data, chapter in
            data.append(bytes(chapter.start.convertScale(Self.timescale, method: .default).value))
            data.append(UInt8(chapter.title.count))
            data.append(chapter.title)
        }
    }

    /// Those of a video that shows these ranges one after another. The times of chapters are rounded, so one that starts
    /// or ends where a range does may seem to be shown for a moment. There may be more chapters after a full list, so
    /// its last one isn't taken to go on where a range starts later.
    func shown(in ranges: [CMTimeRange]) -> ChapterList {
        let sorted = chapters.sorted { $0.start < $1.start }
        let gap = KeyframeScanner.roundingGap
        var shown: [Chapter] = []
        var last: Int?
        var offset = CMTime.zero
        var previousEnd: CMTime?
        for range in ranges {
            let known = sorted.enumerated().compactMap { i, chapter -> (index: Int, chapter: Chapter)? in
                // The chapter goes on until the next one.
                let end = i + 1 < sorted.count ? min(sorted[i + 1].start, range.end) : range.end
                let start = max(chapter.start, range.start)
                let mayHaveEnded = i + 1 == Self.maximumCount && i + 1 == sorted.count && start - chapter.start > gap
                guard end - start > gap, !mayHaveEnded else { return nil }
                let delay = start - range.start
                return (i, Chapter(start: delay > gap ? offset + delay : offset, title: chapter.title))
            }
            // Without a title, or the chapter of the range before would seem to go on after a jump.
            if known.first?.chapter.start != offset, range.start != previousEnd, shown.last?.title.isEmpty == false {
                shown.append(Chapter(start: offset, title: Data()))
                last = nil
            }
            for (i, chapter) in known where i != last {
                shown.append(chapter)
                last = i
            }
            offset = offset + range.duration
            previousEnd = range.end
        }
        return ChapterList(chapters: Array(shown.prefix(Self.maximumCount)))
    }
}
