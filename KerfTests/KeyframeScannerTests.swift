import AVFoundation
import Foundation
import Testing
@testable import Kerf

final class KeyframeScannerTests: Sendable {
    let source: URL
    let folder: URL

    init() async throws {
        source = try await TestVideo.make(seconds: 2, keyframeInterval: 15)
        folder = try TestVideo.makeTemporaryFolder()
    }

    deinit {
        try? FileManager.default.removeItem(at: source)
        try? FileManager.default.removeItem(at: folder)
    }

    private func result(_ url: URL) async throws -> KeyframeScanner.Result {
        let asset = AVURLAsset(url: url)
        let track = try #require(try await asset.loadTracks(withMediaType: .video).first)
        return try await KeyframeScanner.scan(asset: asset, track: track)
    }

    private func scan(_ url: URL? = nil) async throws -> [Double] {
        try await result(url ?? source).keyframes.map(\.seconds)
    }

    private func makeVideo(codec: AVVideoCodecType) async throws -> URL {
        guard codec != .h264 else { return try copyOfSource() }
        let video = folder.appendingPathComponent("hevc.mov")
        let session = try #require(AVAssetExportSession(asset: AVURLAsset(url: source),
                                                        presetName: AVAssetExportPresetHEVCHighestQuality))
        session.outputURL = video
        session.outputFileType = .mov
        await session.export()
        try #require(session.status == .completed)
        return video
    }

    private func copyOfSource() throws -> URL {
        let video = folder.appendingPathComponent("copy.mov")
        try FileManager.default.copyItem(at: source, to: video)
        return video
    }

    private func expect(_ keyframes: [Double], toMatch expected: [Double]) {
        #expect(keyframes.count == expected.count, "\(keyframes), expected \(expected)")
        for (a, b) in zip(keyframes, expected) {
            #expect(isApproximately(a, b, tolerance: 0.002), "\(keyframes), expected \(expected)")
        }
    }

    /// A precise cut hides the frames before its start with an edit list.
    @Test func keyframesFollowTheEditListOfAPreciseCut() async throws {
        let output = folder.appendingPathComponent("cut.mov")
        try await Exporter.export(asset: AVURLAsset(url: source), timeRange: range(0.7, 1.9),
                                  to: output, fileType: .mov) { _ in }

        let expected = try await scan().filter { $0 >= 0.7 && $0 < 1.9 }.map { $0 - 0.7 }
        try #require(!expected.isEmpty)
        expect(try await scan(output), toMatch: expected)
    }

    @Test func keyframesFollowAnEditListWithSeveralEdits() async throws {
        let composition = try await Exporter.makeComposition(asset: AVURLAsset(url: source),
                                                             ranges: [range(0.2, 0.7), range(1.2, 1.9)])
        let output = folder.appendingPathComponent("cut.mov")
        try await Exporter.export(asset: composition, timeRange: nil, to: output, fileType: .mov) { _ in }

        let all = try await scan()
        let expected = all.filter { $0 >= 0.2 && $0 < 0.7 }.map { $0 - 0.2 }
            + all.filter { $0 >= 1.2 && $0 < 1.9 }.map { $0 - 1.2 + 0.5 }
        try #require(expected.count >= 2)
        expect(try await scan(output), toMatch: expected)
    }

    /// Between two keyframes, there are none to see.
    @Test func aPreciseCutMayHideAllKeyframes() async throws {
        let output = folder.appendingPathComponent("cut.mov")
        try await Exporter.export(asset: AVURLAsset(url: source), timeRange: range(0.6, 0.9),
                                  to: output, fileType: .mov) { _ in }
        #expect(try await scan(output).isEmpty)
    }

    /// As after a download that stopped early: the header is there, but not all frames.
    /// The keyframes found until then would look like all there are.
    @Test(arguments: [0, 0.6, 0.98])
    func aVideoWithoutAllItsFramesFails(kept: Double) async throws {
        let video = try await TestVideo.exportWithHeaderFirst(AVURLAsset(url: source), in: folder)
        // The whole file can be scanned, so only the missing frames can make it fail.
        #expect(try await scan(video).count >= 4)
        try TestVideo.keepFrames(kept, of: video)
        await #expect(throws: KeyframeScanner.IncompleteVideo.self) { try await self.scan(video) }
    }

    private func missingRanges(of video: URL) async throws -> [CMTimeRange] {
        try await incompleteVideo(video).missing
    }

    private func incompleteVideo(_ video: URL) async throws -> KeyframeScanner.IncompleteVideo {
        try #require(await #expect(throws: KeyframeScanner.IncompleteVideo.self) { try await self.scan(video) })
    }

    /// The keyframes that are left are the same as those of the complete video.
    private func expectKeyframes(of incomplete: KeyframeScanner.IncompleteVideo, among all: [Double]) {
        let left = all.filter { time in
            !incomplete.missing.contains { $0.start.seconds - 0.001 < time && time < $0.end.seconds - 0.001 }
        }
        #expect(left.count > 0 && left.count < all.count)
        expect(incomplete.found.keyframes.map(\.seconds), toMatch: left)
    }

    /// Also with ends a little earlier.
    private func exportUpTo(_ start: CMTime, of video: URL) async throws {
        for milliseconds in [0, 5, 10, 20, 30, 40] as [Int64] {
            let end = start - CMTime(value: milliseconds, timescale: 1000)
            try await Exporter.export(asset: AVURLAsset(url: video), timeRange: CMTimeRange(start: .zero, end: end),
                                      to: folder.appendingPathComponent("start-\(milliseconds).mov"),
                                      fileType: .mov) { _ in }
        }
    }

    private func expectExportToFail(of video: URL, in timeRange: CMTimeRange) async {
        let output = folder.appendingPathComponent("fails.mov")
        await #expect(throws: ExportError.self) {
            try await Exporter.export(asset: AVURLAsset(url: video), timeRange: timeRange,
                                      to: output, fileType: .mov) { _ in }
        }
    }

    enum VideoKind: CaseIterable {
        case plain, reordered, compressedSound, uncompressedSound, extraTracks, secondVideo

        var fitsMP4: Bool { [.plain, .reordered, .compressedSound].contains(self) }
    }

    /// Everything up to the missing part can be exported, but nothing of it. Frames can be stored in
    /// another order than they're shown in, and the sound can end before the picture.
    // With uncompressed sound, no frames are in the first half of the file.
    @Test(arguments: [0.55, 0.7, 0.85], VideoKind.allCases)
    func theMissingPartIsWhatCannotBeExported(kept: Double, kind: VideoKind) async throws {
        let long = try await TestVideo.make(
            seconds: 4, frameTimes: kind == .reordered ? (0..<120).map { $0 * 20 } : nil,
            withTimecode: kind == .extraTracks, withChapters: kind == .extraTracks)
        defer { try? FileManager.default.removeItem(at: long) }
        var original = long
        if kind == .compressedSound || kind == .uncompressedSound {
            original = try await TestVideo.makeWithSound(
                seconds: 4, compressed: kind == .compressedSound, in: folder)
        }
        if kind == .secondVideo {
            original = folder.appendingPathComponent("two-videos.mov")
            try await TestVideo.combine([(long, .video), (long, .video)], to: original) { _, _ in }
        }
        let video = try await TestVideo.exportWithHeaderFirst(
            AVURLAsset(url: original), as: kind.fitsMP4 ? .mp4 : .mov, in: folder)
        let keyframes = try await scan(video)
        try TestVideo.keepFrames(kept, of: video)
        let incomplete = try await incompleteVideo(video)
        let missing = incomplete.missing
        #expect(missing.count == 1, "\(missing)")
        let start = try #require(missing.first).start
        if kind == .plain || kind == .reordered {
            expectKeyframes(of: incomplete, among: keyframes)
        } else {
            // Other tracks can end before the picture does.
            let readable = keyframes.filter { $0 < start.seconds - 0.001 }
            expect(Array(incomplete.found.keyframes.map(\.seconds).prefix(readable.count)), toMatch: readable)
        }
        #expect(start.seconds > 0.2 && start.seconds < 3.9)
        #expect(isApproximately(try #require(missing.last).end.seconds, 4, tolerance: 0.1))

        let asset = AVURLAsset(url: video)
        try await Exporter.export(asset: asset, timeRange: CMTimeRange(start: .zero, end: start),
                                  to: folder.appendingPathComponent("rest.mov"), fileType: .mov) { _ in }
        let beyond = CMTimeRange(start: .zero, end: start + CMTime(value: 1, timescale: 10))
        await expectExportToFail(of: video, in: beyond)
    }

    @Test func rangesCloseToEachOtherAreJoined() {
        let ranges = [range(3, 4), range(0, 1), range(1.1, 2), range(0.2, 0.4), range(3.5, 5)]
        #expect(KeyframeScanner.merged(ranges) == [range(0, 1), range(1.1, 2), range(3, 5)])
        #expect(KeyframeScanner.merged(ranges, across: CMTime(value: 1, timescale: 2)) == [range(0, 2), range(3, 5)])
        #expect(KeyframeScanner.merged([]) == [])
    }

    @Test func missingPartsAreShownWhereTheEditsShowThem() {
        func edit(_ source: CMTimeRange, _ target: CMTimeRange) -> CMTimeMapping {
            CMTimeMapping(source: source, target: target)
        }
        // A short edit between two missing ones isn't missing, although it's between them.
        let edits = [edit(range(5, 6), range(0, 1)), edit(range(0, 0.25), range(1, 1.25)),
                     edit(range(6, 7), range(1.25, 2.25))]
        #expect(KeyframeScanner.merged(KeyframeScanner.shown([range(5, 7)], edits: edits))
            == [range(0, 1), range(1.25, 2.25)])
        // The last frame stays on screen.
        let still = [edit(range(0, 4), range(0, 4)), edit(range(3.5, 3.5), range(4, 9))]
        #expect(KeyframeScanner.shown([range(3.25, 4)], edits: still) == [range(3.25, 4), range(4, 9)])
        #expect(KeyframeScanner.shown([range(1, 2)], edits: still) == [range(1, 2)])
    }

    /// The frames up to the next keyframe build on the missing ones.
    @Test func theMissingPartGoesOnUntilTheNextKeyframe() async throws {
        let long = try await TestVideo.make(seconds: 6, keyframeInterval: 45)
        defer { try? FileManager.default.removeItem(at: long) }
        let video = try await TestVideo.exportWithHeaderFirst(AVURLAsset(url: long), in: folder)
        let keyframes = try await scan(video)
        try TestVideo.moveFramesPastTheEnd(of: video) { $0 / 2 }
        let incomplete = try await incompleteVideo(video)
        expectKeyframes(of: incomplete, among: keyframes)
        let missing = incomplete.missing
        #expect(missing.count == 1)
        let end = try #require(missing.first).end
        #expect(end.seconds < 5.9)
        #expect(keyframes.contains { isApproximately($0, end.seconds, tolerance: 0.002) }, "\(missing), \(keyframes)")

        let asset = AVURLAsset(url: video)
        try await Exporter.export(asset: asset, timeRange: CMTimeRange(start: end, end: CMTime(value: 6, timescale: 1)),
                                  to: folder.appendingPathComponent("rest.mov"), fileType: .mov) { _ in }
    }

    /// Older MOV files can start with other parts than those of today.
    @Test(arguments: ["pnot", "udta"])
    func missingFramesAreNoticedWhateverTheFileStartsWith(type: String) async throws {
        let video = try await TestVideo.exportWithHeaderFirst(AVURLAsset(url: source), in: folder)
        var data = try Data(contentsOf: video)
        data.replaceSubrange(4..<8, with: Data(type.utf8))
        let renamed = folder.appendingPathComponent("\(type).mov")
        try data.write(to: renamed)
        #expect(try await scan(renamed).count >= 4)
        try TestVideo.keepFrames(0.6, of: renamed)
        await #expect(throws: KeyframeScanner.IncompleteVideo.self) { try await self.scan(renamed) }
    }

    /// Frames after the end of an edit are read, but hidden. Before a last edit of one frame,
    /// they can reach the end of the video, although that edit's frames weren't read yet.
    @Test(arguments: 15...20)
    func hiddenFramesDoNotCountAsTheEnd(firstEditFrames: Int64) async throws {
        let reordered = try await TestVideo.make(seconds: 4, frameTimes: (0..<120).map { $0 * 20 })
        defer { try? FileManager.default.removeItem(at: reordered) }
        func frames(_ start: Int64, _ end: Int64) -> CMTimeRange {
            CMTimeRange(start: CMTime(value: start, timescale: 30), end: CMTime(value: end, timescale: 30))
        }
        let composition = try await Exporter.makeComposition(
            asset: AVURLAsset(url: reordered), ranges: [frames(0, firstEditFrames), frames(70, 71)])
        let video = try await TestVideo.exportWithHeaderFirst(composition, in: folder)
        _ = try await scan(video)
        try TestVideo.keepFrames(0.9, of: video)
        await #expect(throws: KeyframeScanner.IncompleteVideo.self) { try await self.scan(video) }
    }

    /// The reader doesn't mark the end of these.
    @Test func aCompleteAVIIsNotCalledIncomplete() async throws {
        let video = try TestVideo.makeAVI(frames: 60, in: folder)
        #expect(try await scan(video).count == 60)
        #expect(try await AVURLAsset(url: video).loadTracks(withMediaType: .audio).count == 1)
    }

    /// These don't have a list with the locations of their frames.
    @Test func aCompleteTransportStreamIsNotCalledIncomplete() async throws {
        let all = try await scan()
        let stream = try await TestVideo.makeTransportStream(from: source, in: folder)
        #expect(try await scan(stream).count == all.count)
        #expect(try await result(stream).damaged.isEmpty)
        #expect(try await AVURLAsset(url: stream).loadTracks(withMediaType: .audio).count == 1)
    }

    /// Otherwise, their last frame is sometimes left out of exports. Which ones is up to the encoder.
    @Test func transportStreamsAreReadFromAnotherAsset() async throws {
        let stream = try await TestVideo.makeTransportStream(from: source, in: folder)
        for (video, isStream) in [(source, false), (stream, true)] {
            let asset = AVURLAsset(url: video, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
            let track = try #require(try await asset.loadTracks(withMediaType: .video).first)
            let toRead = try await KeyframeScanner.trackToRead(track, of: asset)
            #expect((toRead.asset !== asset) == isStream)
            #expect(toRead.track.asset === toRead.asset)
            #expect(toRead.track.trackID == track.trackID && toRead.track.mediaType == .video)
        }
    }

    /// The same goes for exports to the end of a stream.
    @Test func exportsOfTransportStreamsUseAnotherAsset() async throws {
        let stream = try await TestVideo.makeTransportStream(from: source, in: folder)
        for (video, isStream) in [(source, false), (stream, true)] {
            let asset = AVURLAsset(url: video, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
            let own = try await TransportStream.ownAsset(for: asset)
            let ownCopy = try await TransportStream.ownAsset(for: asset, number: 4)
            #expect((own != nil) == isStream && (ownCopy != nil) == isStream)
            guard let own, let ownCopy else { continue }
            // Merges tell them apart by their URLs.
            let urls = [asset.url, own.url, ownCopy.url, try #require(Exporter.secondCopy(of: asset)).url]
            #expect(Set(urls).count == 4 && Set(urls.map(\.path)).count == 1)
        }
    }

    /// What the system says about a stream depends on how much of it was already read.
    @Test func aTransportStreamIsRecognizedAfterItWasRead() async throws {
        let stream = try await TestVideo.makeTransportStream(from: source, in: folder)
        let asset = AVURLAsset(url: stream, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
        await TransportStream.rememberContents(of: asset)
        let reader = try AVAssetReader(asset: asset)
        for track in try await asset.load(.tracks) {
            reader.add(AVAssetReaderTrackOutput(track: track, outputSettings: nil))
        }
        try #require(reader.startReading())
        for output in reader.outputs { while output.copyNextSampleBuffer() != nil {} }
        #expect(try await TransportStream.ownAsset(for: asset) != nil)
    }

    @Test func onlyExportsNearTheEndOpenTheStreamAgain() async throws {
        let long = try await TestVideo.make(seconds: 20)
        defer { try? FileManager.default.removeItem(at: long) }
        let asset = AVURLAsset(url: long)
        #expect(try await !TransportStream.mayReachEnd([range(0, 5)], of: asset))
        #expect(try await TransportStream.mayReachEnd([range(0, 5), range(6, 20)], of: asset))
        #expect(try await TransportStream.mayReachEnd([range(0, 19.5)], of: asset))

        // The sound goes on for longer than that.
        let sound = folder.appendingPathComponent("long.caf")
        try TestVideo.writeSilence(seconds: 40, to: sound)
        let video = folder.appendingPathComponent("long-sound.mov")
        try await TestVideo.combine([(long, .video), (sound, .audio)], to: video) { _, _ in }
        #expect(try await TransportStream.mayReachEnd([range(15, 20)], of: AVURLAsset(url: video)))
    }

    /// As while it's still being recorded. The keyframes have to be those of the video that was opened.
    @Test func aTransportStreamThatChangedIsNotReadAgain() async throws {
        let stream = try await TestVideo.makeTransportStream(from: source, in: folder)
        let complete = try Data(contentsOf: stream)
        try complete.prefix(complete.count / 188 / 2 * 188).write(to: stream)
        let asset = AVURLAsset(url: stream, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
        let track = try #require(try await asset.loadTracks(withMediaType: .video).first)
        _ = try await track.load(.timeRange)

        try complete.write(to: stream)
        #expect(try await KeyframeScanner.trackToRead(track, of: asset).asset === asset)
        #expect(try await TransportStream.ownAsset(for: asset) == nil)
    }

    /// They don't say how long they should be, so one that was cut off is just a shorter video.
    @Test func allThatIsLeftOfATransportStreamCanBeExported() async throws {
        let stream = try await TestVideo.makeTransportStream(from: source, in: folder)
        let complete = try await TestVideo.duration(of: stream)
        let data = try Data(contentsOf: stream)
        // In the middle of a packet of 188 bytes.
        try data.prefix(data.count / 188 / 2 * 188 + 77).write(to: stream)

        let left = try await TestVideo.duration(of: stream)
        #expect(left > complete * 0.3 && left < complete * 0.7)
        #expect(try await !scan(stream).isEmpty)
        let output = folder.appendingPathComponent("left.mov")
        try await Exporter.export(asset: AVURLAsset(url: stream), timeRange: range(0, left),
                                  to: output, fileType: .mov) { _ in }
        #expect(isApproximately(try await TestVideo.duration(of: output), left, tolerance: 0.05))
    }

    /// The system stops reading it before its end, but reports no error.
    @Test func keyframesOfADamagedTransportStreamAreFound() async throws {
        let stream = try await TestVideo.makeTransportStream(seconds: 20, damagedPackets: 150, in: folder)
        // As the app opens it.
        let asset = AVURLAsset(url: stream, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
        let track = try #require(try await asset.loadTracks(withMediaType: .video).first)
        let result = try await KeyframeScanner.scan(asset: asset, track: track)
        let end = try await asset.load(.duration).seconds
        #expect(result.keyframes.count >= 15)
        #expect(zip(result.keyframes, result.keyframes.dropFirst()).allSatisfy(<))
        #expect(isApproximately(try #require(result.damaged.last).end.seconds, end, tolerance: 0.2))
    }

    /// The reader goes on after them without an error. The frames up to the next keyframe build on them.
    @Test(arguments: [40..<44, 43..<50])
    func framesThatATransportStreamLostAreDamaged(lost: Range<Int>) async throws {
        let video = try await TestVideo.make(seconds: 4, keyframeInterval: 30)
        defer { try? FileManager.default.removeItem(at: video) }
        let stream = try await TestVideo.makeTransportStream(from: video, seconds: 4, lost: Set(lost), in: folder)
        let result = try await result(stream)
        let start = try await AVURLAsset(url: stream).loadTracks(withMediaType: .video)[0].load(.timeRange).start.seconds
        try #require(result.damaged.count == 1, "\(result.damaged)")
        #expect(isApproximately(result.damaged[0].start.seconds - start, Double(lost.lowerBound) / 30))
        #expect(isApproximately(result.damaged[0].end.seconds - start, 2))
        #expect(result.keyframes.count == 4)
    }

    @Test func manyLostFramesAreAllNoticed() async throws {
        let video = try await TestVideo.make(seconds: 4, keyframeInterval: 30)
        defer { try? FileManager.default.removeItem(at: video) }
        let lost = Set(stride(from: 10, to: 120, by: 15))
        let stream = try await TestVideo.makeTransportStream(from: video, seconds: 4, lost: lost, in: folder)
        #expect(try await result(stream).damaged.count == 4)
    }

    @Test func zerosThatFillUpATransportStreamAreNotDamage() async throws {
        let stream = try await TestVideo.makeTransportStream(from: source, zerosAfterFrames: 500, in: folder)
        #expect(try await result(stream).damaged.isEmpty)
    }

    /// As in a screen recording by a busy computer.
    @Test func framesThatWereNeverRecordedAreNotCalledDamaged() async throws {
        let times = (0..<120).filter { ![40, 41, 77].contains($0) }.map { Int64($0) * 20 }
        let video = try await TestVideo.make(seconds: 4, keyframeInterval: 30, frameTimes: times, keepsFrameOrder: true)
        defer { try? FileManager.default.removeItem(at: video) }
        let stream = try await TestVideo.makeTransportStream(from: video, seconds: 4, in: folder)
        #expect(try await result(stream).damaged.isEmpty)
    }

    @Test func lostFramesAreFoundAroundALostKeyframe() {
        // Keyframes every 10 frames. The one at 20 is among those lost. The first frame left is damaged.
        var stream = KeyframeScanner.StreamFrames()
        for index in 0..<60 where !(18..<23).contains(index) {
            let time = Double(index) / 10
            stream.add(decoded: time, shown: time + 0.2, isSync: index % 10 == 0,
                       followsLoss: index == 23 ? nil : index == 24)
        }
        let parts = stream.lostParts()
        #expect(parts.count == 1)
        #expect(isApproximately(parts[0].start.seconds, 2))
        #expect(isApproximately(parts[0].end.seconds, 3.2))
        #expect(KeyframeScanner.StreamFrames().lostParts().isEmpty)
    }

    /// Where the reader stops, the rest of the keyframes are found in another way.
    @Test func keyframesAfterAMissingPartCountAsOpenLikeTheOthers() async throws {
        let original = try TestVideo.makeWithOpenKeyframes(in: folder)
        let video = folder.appendingPathComponent("groups.mov")
        try await TestVideo.write(TestVideo.samples(of: original, .video), to: video,
                                  groupDuration: CMTime(value: 1, timescale: 10))
        let all = try await result(video)
        try #require(all.keyframes.count == 3 && all.openKeyframes.count == 2)
        let complete = try Data(contentsOf: video)
        // After the second keyframe. A reader that gets to missing frames drops some of those before them, but not
        // each time.
        try TestVideo.moveFramesPastTheEnd(of: video) { $0 / 2 }
        for _ in 0..<500 {
            let found = try await incompleteVideo(video).found
            expect(found.keyframes.map(\.seconds), toMatch: all.keyframes.map(\.seconds))
            expect(found.openKeyframes.map(\.seconds).sorted(), toMatch: all.openKeyframes.map(\.seconds))
        }
        // Nothing can be read before the first frames.
        try complete.write(to: video)
        try TestVideo.moveFramesPastTheEnd(of: video) { _ in 0 }
        let found = try await incompleteVideo(video).found
        expect(found.keyframes.map(\.seconds), toMatch: all.openKeyframes.map(\.seconds))
        expect(found.openKeyframes.map(\.seconds).sorted(), toMatch: all.openKeyframes.map(\.seconds))
    }

    /// As when a download ends just then. The scan may also end first.
    @Test func framesThatArriveDuringTheScanAreRead() async throws {
        let long = try await TestVideo.makeWithSound(seconds: 20, compressed: true, in: folder)
        let video = try await TestVideo.exportWithHeaderFirst(AVURLAsset(url: long), in: folder)
        let all = try await scan(video)
        let data = try Data(contentsOf: video)
        let size = data.count * 7 / 10
        for delay in 0..<60 {
            let file = folder.appendingPathComponent("\(delay).mp4")
            try data.prefix(size).write(to: file)
            let found = Task { try await self.scan(file) }
            try await Task.sleep(for: .microseconds(500 + delay * 200))
            let handle = try FileHandle(forWritingTo: file)
            try handle.seekToEnd()
            try handle.write(contentsOf: data.suffix(from: size))
            try handle.close()
            do {
                expect(try await found.value, toMatch: all)
            } catch let error as KeyframeScanner.IncompleteVideo {
                // Not only the sound.
                #expect(error.found.keyframes.count < all.count, "\(error.missing)")
            }
        }
    }

    @Test func lostPicturesOfADamagedTransportStreamAreNoticed() async throws {
        let stream = try await TestVideo.makeTransportStream(seconds: 20, damagedPackets: 150, in: folder)
        let asset = AVURLAsset(url: stream, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
        let end = try await asset.load(.duration).seconds
        for (ranges, count) in [([range(0, end)], 1), ([range(0, 1), range(2, end)], 1), ([range(1, end), range(2, end)], 2),
                                ([range(0, 1)], 0), ([range(0, 1), range(2, 3)], 0)] {
            let output = folder.appendingPathComponent("\(UUID()).mov")
            try await Exporter.exportMerged(asset: asset, ranges: ranges, to: output, fileType: .mov) { _ in }
            let lost = try await TransportStream.lostPictures(in: AVURLAsset(url: output), ranges: ranges, of: asset)
            #expect(lost.count == count)
            #expect(lost.allSatisfy { $0.seconds > 10 && $0.seconds < end - 0.1 })
        }
    }

    /// As in recordings that start in the middle of a program. The first picture is the next keyframe.
    @Test func aTransportStreamCanStartWithSoundOnly() async throws {
        let video = try await TestVideo.make(seconds: 4, keyframeInterval: 30)
        defer { try? FileManager.default.removeItem(at: video) }
        let stream = try await TestVideo.makeTransportStream(from: video, seconds: 4, lost: Set(0..<30), in: folder)
        let asset = AVURLAsset(url: stream, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
        let track = try #require(try await asset.loadTracks(withMediaType: .video).first)
        let frames = try await FrameStepper.Source(track, duration: asset.load(.duration)).frames()
        let first = try #require(frames.firstFrame)
        #expect(first.seconds > 0.5)
        // Such as for a snapshot.
        #expect(frames.timeWithFrame(near: .zero) == first)

        for (ranges, name) in [([range(0, 2), range(2.5, 3)], "merged.mov"), ([range(0, 0.6)], "sound.mov")] {
            let output = folder.appendingPathComponent(name)
            try await Exporter.exportMerged(asset: asset, ranges: ranges, to: output, fileType: .mov) { _ in }
            #expect(try await TransportStream.lostPictures(in: AVURLAsset(url: output), ranges: ranges, of: asset).isEmpty)
        }
    }

    @Test func lostPicturesOfASecondVideoTrackAreNoticed() async throws {
        let video = try await TestVideo.make(seconds: 4, keyframeInterval: 30)
        defer { try? FileManager.default.removeItem(at: video) }
        let stream = try await TestVideo.makeTransportStream(from: video, seconds: 4, videoTracks: 2, in: folder)
        let asset = AVURLAsset(url: stream, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
        try #require(try await asset.loadTracks(withMediaType: .video).count == 2)
        for (tracks, expected) in [([video, video], []), ([video, source], [2]), ([source, video], [2]), ([video], [0.0])] {
            let output = folder.appendingPathComponent("\(UUID()).mov")
            try await TestVideo.combine(tracks.map { ($0, .video) }, to: output) { _, _ in }
            let lost = try await TransportStream.lostPictures(in: AVURLAsset(url: output), ranges: [range(0, 4)], of: asset)
            #expect(lost.count == expected.count)
            for (time, expected) in zip(lost, expected) {
                #expect(isApproximately(time.seconds, expected, tolerance: 0.05))
            }
        }
    }

    /// The system doesn't list an empty track.
    @Test(arguments: [false, true])
    func exportsOfTwoVideoTracksLoseNoPictures(isSecondEmpty: Bool) async throws {
        let video = try await TestVideo.make(seconds: 4, keyframeInterval: 30)
        defer { try? FileManager.default.removeItem(at: video) }
        let stream = try await TestVideo.makeTransportStream(from: video, seconds: 4, videoTracks: 2,
                                                             isSecondEmpty: isSecondEmpty, in: folder)
        let asset = AVURLAsset(url: stream, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
        let ranges = [range(0, 1), range(2, 4)]
        let merged = folder.appendingPathComponent("merged.mov"), cut = folder.appendingPathComponent("cut.mov")
        try await Exporter.exportMerged(asset: asset, ranges: ranges, to: merged, fileType: .mov) { _ in }
        try await Exporter.export(asset: asset, timeRange: ranges[1], to: cut, fileType: .mov) { _ in }
        for (output, ranges) in [(merged, ranges), (cut, [ranges[1]])] {
            let output = AVURLAsset(url: output)
            #expect(try await output.loadTracks(withMediaType: .video).count == (isSecondEmpty ? 1 : 2))
            #expect(try await TransportStream.lostPictures(in: output, ranges: ranges, of: asset).isEmpty)
        }
        // The first track ends early.
        let short = folder.appendingPathComponent("short.mov")
        try await TestVideo.combine([(source, .video)], to: short) { _, _ in }
        #expect(try await !TransportStream.lostPictures(in: AVURLAsset(url: short), ranges: [range(0, 4)], of: asset).isEmpty)
    }

    /// The sound can still be there, so that the export succeeds.
    @Test func picturesThatEndBeforeTheSoundAreNoticed() async throws {
        let stream = try await TestVideo.makeTransportStream(seconds: 4, damagedPackets: 0, in: folder)
        let asset = AVURLAsset(url: stream, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
        let sound = folder.appendingPathComponent("long.caf")
        try TestVideo.writeSilence(seconds: 4, to: sound)
        let soundOnly = try await TransportStream.lostPictures(
            in: AVURLAsset(url: sound), ranges: [range(0.5, 1.5), range(2, 3)], of: asset)
        #expect(soundOnly.map(\.seconds) == [0.5, 2])

        let output = folder.appendingPathComponent("short-video.mov")
        try await TestVideo.combine([(source, .video), (sound, .audio)], to: output) { _, _ in }
        let lost = try await TransportStream.lostPictures(in: AVURLAsset(url: output), ranges: [range(0, 4)], of: asset)
        #expect(lost.count == 1)
        #expect(isApproximately(try #require(lost.first).seconds, 2, tolerance: 0.05))
    }

    @Test func intactTransportStreamsLoseNoPictures() async throws {
        let stream = try await TestVideo.makeTransportStream(seconds: 20, damagedPackets: 0, in: folder)
        let asset = AVURLAsset(url: stream, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
        let end = try await asset.load(.duration).seconds
        for ranges in [[range(0, end)], [range(0.51, 3.27)], [range(0, 1), range(2.03, end)]] {
            let output = folder.appendingPathComponent("\(UUID()).mov")
            try await Exporter.exportMerged(asset: asset, ranges: ranges, to: output, fileType: .mov) { _ in }
            #expect(try await TransportStream.lostPictures(in: AVURLAsset(url: output), ranges: ranges, of: asset).isEmpty)
        }
        #expect(try await result(stream).damaged.isEmpty)
    }

    /// The damage is copied, but may not spread to the rest.
    @Test func damageInTheMiddleDoesNotAffectOtherFrames() async throws {
        func frames(of url: URL) async throws -> [Data] {
            try await TestVideo.samples(of: url, .video).map { try #require($0.dataBuffer).dataBytes() }
        }
        let damaged = try copyOfSource()
        try await TestVideo.damage(damaged, 0.5..<1)
        let intact = try await frames(of: source), all = try await frames(of: damaged)
        try #require(zip(intact, all).filter { $0 != $1 }.count == 15)

        #expect(try await scan(damaged) == scan())
        let output = folder.appendingPathComponent("all.mov")
        try await Exporter.export(asset: AVURLAsset(url: damaged), timeRange: range(0, 2),
                                  to: output, fileType: .mov) { _ in }
        #expect(try await frames(of: output) == all)
        let rest = folder.appendingPathComponent("rest.mov")
        try await Exporter.export(asset: AVURLAsset(url: damaged), timeRange: range(1, 2),
                                  to: rest, fileType: .mov) { _ in }
        #expect(try await frames(of: rest) == Array(intact.suffix(30)))
    }

    /// Either a gap or other data. The frames up to the next keyframe build on the damaged ones.
    @Test(arguments: [(0.5..<1, 0), (0.5..<1, 0xA5), (0.7..<0.8, 0), (0.7..<0.8, 0xA5)] as [(Range<Double>, UInt8)],
          [AVVideoCodecType.h264, .hevc])
    func damagedPartsAreFound(_ damage: (times: Range<Double>, byte: UInt8), codec: AVVideoCodecType) async throws {
        let video = try await makeVideo(codec: codec)
        #expect(try await result(video).damaged.isEmpty)
        try await TestVideo.damage(video, damage.times, with: damage.byte)
        let result = try await result(video)
        let next = try #require(result.keyframes.map(\.seconds).first { $0 >= damage.times.upperBound - 0.001 })
        #expect(result.damaged.count == 1)
        let damaged = try #require(result.damaged.first)
        // HEVC frames shown a little earlier can build on the damaged ones too.
        let tolerance = codec == .hevc ? 0.15 : 0.01
        #expect(isApproximately(damaged.start.seconds, damage.times.lowerBound, tolerance: tolerance))
        #expect(isApproximately(damaged.end.seconds, next))
    }

    /// Every frame is a keyframe, so those in between can be played.
    @Test func framesBetweenDamagedOnesAreNotCalledDamaged() async throws {
        let video = try await TestVideo.make(seconds: 2, keyframeInterval: 1)
        defer { try? FileManager.default.removeItem(at: video) }
        try await TestVideo.damage(video, 1..<1.03)
        try await TestVideo.damage(video, 1.4..<1.43)
        let damaged = try await result(video).damaged
        try #require(damaged.count == 2, "\(damaged)")
        #expect(isApproximately(damaged[0].end.seconds, 1.033))
        #expect(isApproximately(damaged[1].start.seconds, 1.4))
    }

    /// Showing an earlier part later doesn't mean that frames are stored in another order.
    @Test func framesBetweenDamagedOnesAreNotCalledDamagedInALaterEdit() async throws {
        let video = try await TestVideo.make(seconds: 1, keyframeInterval: 1)
        defer { try? FileManager.default.removeItem(at: video) }
        try TestVideo.setEdits(of: video, [range(0.5, 1), range(0, 0.5)])
        try await TestVideo.damage(video, 0.1..<0.13)
        try await TestVideo.damage(video, 0.4..<0.43)
        let damaged = try await result(video).damaged
        try #require(damaged.count == 2, "\(damaged)")
        #expect(isApproximately(damaged[0].start.seconds, 0.6))
        #expect(isApproximately(damaged[0].end.seconds, 0.633))
        #expect(isApproximately(damaged[1].start.seconds, 0.9))
    }

    /// Decoding can start at these too, but frames stored after one and shown before it still need others.
    @Test func damageEndsAtAPartialSyncFrame() async throws {
        let video = try copyOfSource()
        try await TestVideo.damage(video, 0.7..<0.8)
        var frames = try await TestVideo.samples(of: video, .video)
        frames.swapAt(26, 27)
        for index in frames.indices {
            let frame = frames[index]
            let timing = CMSampleTimingInfo(duration: frame.duration, presentationTimeStamp: frame.presentationTimeStamp,
                                            decodeTimeStamp: CMTime(value: CMTimeValue(index), timescale: 30))
            let isSync = !(frame.sampleAttachments[0][.notSync] as? Bool ?? false)
            frames[index] = try CMSampleBuffer(copying: frame, withNewTiming: [timing])
            frames[index].sampleAttachments[0][.notSync] = !isSync
        }
        frames[26].sampleAttachments[0][.notSync] = true
        frames[26].sampleAttachments[0][.partialSync] = true
        var damage = KeyframeScanner.Damage()
        frames.forEach { damage.add($0) }
        let parts = KeyframeScanner.merged(damage.parts)
        #expect(parts.count == 1)
        #expect(isApproximately(try #require(parts.first).start.seconds, 0.7))
        #expect(isApproximately(try #require(parts.first).end.seconds, 0.9))
    }

    /// Otherwise a keyframe cut could start at the beginning of the video.
    @Test(arguments: [AVFileType.mov, .mp4])
    func cutsCanStartAtPartialSyncFrames(fileType: AVFileType) async throws {
        let video = try await TestVideo.makeWithPartialKeyframes(in: folder)
        let keyframes = try await result(video).keyframes
        try #require(keyframes.count >= 4, "\(keyframes)")
        let asset = AVURLAsset(url: video), end = CMTime(value: 1700, timescale: 600)
        let ext = fileType == .mov ? "mov" : "mp4"
        func expectSameFrames(in output: URL, at outputStart: Double, as start: Double) async throws {
            for offset in stride(from: 0.017, to: 0.4, by: 1.0 / 30) {
                try await expectSameFrame(in: output, at: outputStart + offset, as: video, at: start + offset)
            }
        }
        for (i, keyframe) in keyframes[1...2].enumerated() {
            let output = folder.appendingPathComponent("cut-\(i).\(ext)")
            try await Exporter.export(asset: asset, timeRange: CMTimeRange(start: keyframe, end: end),
                                      to: output, fileType: fileType) { _ in }
            try await expectSameFrames(in: output, at: 0, as: keyframe.seconds)
        }
        let merged = folder.appendingPathComponent("merged.\(ext)")
        try await Exporter.exportMerged(asset: asset, ranges: [range(0, 0.5), CMTimeRange(start: keyframes[2], end: end)],
                                        to: merged, fileType: fileType) { _ in }
        try await expectSameFrames(in: merged, at: 0.5, as: keyframes[2].seconds)
    }

    @Test func partialSyncFramesAreFoundInIncompleteVideos() async throws {
        let original = try await TestVideo.makeWithPartialKeyframes(in: folder)
        let video = try await TestVideo.exportWithHeaderFirst(AVURLAsset(url: original), as: .mov, in: folder)
        let keyframes = try await scan(video)
        try #require(keyframes.count >= 4, "\(keyframes)")
        try TestVideo.keepFrames(0.7, of: video)
        let incomplete = try await incompleteVideo(video)
        #expect(incomplete.found.keyframes.count >= 2)
        expectKeyframes(of: incomplete, among: keyframes)
    }

    @Test func damageDoesNotSpreadFromAFrameThatNoOthersNeed() async throws {
        let video = try copyOfSource()
        try await TestVideo.damage(video, 0.7..<0.73)
        let frames = try await TestVideo.samples(of: video, .video)
        frames[21].sampleAttachments[0][.isDependedOnByOthers] = false
        var damage = KeyframeScanner.Damage()
        frames.forEach { damage.add($0) }
        let parts = KeyframeScanner.merged(damage.parts)
        #expect(parts.count == 1)
        #expect(isApproximately(try #require(parts.first).start.seconds, 0.7))
        #expect(isApproximately(try #require(parts.first).end.seconds, 0.7 + 1.0 / 30))
    }

    @Test func damageGoesOnToTheEndWithoutAnotherKeyframe() async throws {
        let video = try copyOfSource()
        try await TestVideo.damage(video, 1.7..<1.8)
        let damaged = try #require(try await result(video).damaged.first)
        #expect(isApproximately(damaged.start.seconds, 1.7))
        #expect(isApproximately(damaged.end.seconds, 2))
    }

    /// Frames that are stored in another order than they're shown in.
    @Test func damageIsFoundInReorderedFrames() async throws {
        let video = try await TestVideo.make(seconds: 2, frameTimes: (0..<60).map { $0 * 20 })
        defer { try? FileManager.default.removeItem(at: video) }
        #expect(try await result(video).damaged.isEmpty)
        let keyframes = try await scan(video)
        try #require(keyframes.count > 2)
        try await TestVideo.damage(video, keyframes[1]..<keyframes[2])
        let damaged = try await result(video).damaged
        #expect(damaged.count == 1)
        #expect(isApproximately(try #require(damaged.first).start.seconds, keyframes[1], tolerance: 0.1))
        #expect(isApproximately(try #require(damaged.first).end.seconds, keyframes[2], tolerance: 0.1))
    }

    /// Frames stored after an open keyframe but shown before it don't affect those after it.
    @Test func damageBeforeAnOpenKeyframeEndsThere() async throws {
        let video = try TestVideo.makeWithOpenKeyframes(in: folder)
        func isKeyframe(_ sample: CMSampleBuffer) -> Bool {
            !(sample.sampleAttachments[0][.notSync] as? Bool ?? false)
        }
        // The only one stored after the second keyframe and shown before it.
        let intact = try await TestVideo.samples(of: video, .video)
        let index = try #require(intact.indices.dropFirst().first { isKeyframe(intact[$0]) }) + 1
        let start = intact[index].presentationTimeStamp.seconds
        let keyframe = intact[index - 1].presentationTimeStamp.seconds
        try #require(start < keyframe)
        try await TestVideo.damage(video, start..<keyframe)
        let samples = try await TestVideo.samples(of: video, .video)
        // Others can build on it, as in GOPs with more such frames.
        samples[index].sampleAttachments[0][.isDependedOnByOthers] = true
        var damage = KeyframeScanner.Damage()
        for sample in samples { damage.add(sample) }
        let parts = KeyframeScanner.merged(damage.parts)
        #expect(parts.count == 1)
        #expect(isApproximately(try #require(parts.first).start.seconds, start))
        #expect(isApproximately(try #require(parts.first).end.seconds, keyframe), "\(parts)")
    }

    @Test func damageIsShownWhereTheEditsShowIt() async throws {
        let video = try copyOfSource()
        try await TestVideo.damage(video, 1..<1.5)
        let cut = folder.appendingPathComponent("cut.mov")
        try await Exporter.export(asset: AVURLAsset(url: video), timeRange: range(0.7, 1.9),
                                  to: cut, fileType: .mov) { _ in }
        let damaged = try #require(try await result(cut).damaged.first)
        #expect(isApproximately(damaged.start.seconds, 0.3))
        #expect(isApproximately(damaged.end.seconds, 0.8))
    }

    @Test func damageIsAlsoFoundInAnIncompleteVideo() async throws {
        let video = try await TestVideo.exportWithHeaderFirst(AVURLAsset(url: source), in: folder)
        try await TestVideo.damage(video, 0.2..<0.3)
        try TestVideo.keepFrames(0.7, of: video)
        do {
            _ = try await result(video)
            Issue.record("Scanned without the last frames")
        } catch let error as KeyframeScanner.IncompleteVideo {
            #expect(!error.missing.isEmpty)
            #expect(isApproximately(try #require(error.found.damaged.first).start.seconds, 0.2))
        }
    }

    /// The first edit only needs the second keyframe to reach its frames, while the second edit shows it.
    @Test(arguments: [0, 2, 8])
    func openKeyframesInALaterEditAreFound(missingGroup: Int) async throws {
        let original = try TestVideo.makeWithOpenKeyframes(in: folder)
        let video = folder.appendingPathComponent("edits.mov")
        try await TestVideo.write(TestVideo.samples(of: original, .video), to: video,
                                  groupDuration: CMTime(value: 1, timescale: 10))
        try TestVideo.setEdits(of: video, [range(0.6, 1), range(0, 0.5)])
        // Without the one before the first edit.
        func shown(_ found: KeyframeScanner.Result) -> [Double] {
            found.openKeyframes.map(\.seconds).filter { $0 >= 0 }.sorted()
        }
        let all = shown(try await result(video))
        try #require(all.count == 2, "\(all)")
        try TestVideo.moveFramesPastTheEnd(of: video) { _ in missingGroup }
        expect(shown(try await incompleteVideo(video).found), toMatch: all)
    }

    /// The frames just before the second keyframe are stored after it, so the first edit needs it without showing it.
    @Test func aHiddenKeyframeDoesNotMakeTheNextOneOpen() async throws {
        let original = try TestVideo.makeWithOpenKeyframes(in: folder)
        let video = folder.appendingPathComponent("edits.mov")
        try await TestVideo.write(TestVideo.samples(of: original, .video), to: video)
        try TestVideo.setEdits(of: video, [range(0, 0.33334), range(0, 0.5)])
        let found = try await result(video)
        expect(found.keyframes.map(\.seconds), toMatch: [0, 1.0 / 3, 2.0 / 3])
        expect(found.openKeyframes.map(\.seconds), toMatch: [2.0 / 3])
    }

    /// The second edit needs the frames just before its keyframe without showing them, and the third shows them.
    @Test func damageDoesNotGoOnInTheNextEdit() async throws {
        let original = try TestVideo.makeWithOpenKeyframes(in: folder)
        let video = folder.appendingPathComponent("edits.mov")
        try await TestVideo.write(TestVideo.samples(of: original, .video), to: video)
        try await TestVideo.damage(video, 0.1..<0.14)
        try TestVideo.setEdits(of: video, [range(0, 0.2), range(0.66667, 1), range(0.4, 0.66667)])
        let damaged = try await result(video).damaged
        #expect(damaged.count == 1, "\(damaged)")
        #expect(try #require(damaged.last).end.seconds < 0.201, "\(damaged)")
    }

    @Test func openPartialSyncFramesAfterAMissingPartAreFound() async throws {
        let samples = try await TestVideo.samples(of: try TestVideo.makeWithOpenKeyframes(in: folder), .video)
        TestVideo.markKeyframesAsPartial(samples)
        let video = folder.appendingPathComponent("partial open.mov")
        try await TestVideo.write(samples, to: video, groupDuration: CMTime(value: 1, timescale: 10))
        let all = try await result(video).openKeyframes.map(\.seconds)
        try #require(all.count == 2)
        try TestVideo.moveFramesPastTheEnd(of: video) { _ in 0 }
        let found = try await incompleteVideo(video).found
        expect(found.openKeyframes.map(\.seconds).sorted(), toMatch: all)
    }

    @Test func aFileThatMovedCanStillBeRead() throws {
        let video = try copyOfSource()
        let file = KeyframeScanner.SourceFile(of: AVURLAsset(url: video), staysOpen: true)
        let moved = folder.appendingPathComponent("moved elsewhere.mp4")
        try FileManager.default.moveItem(at: video, to: moved)
        #expect(file.canRead)
        try FileManager.default.removeItem(at: moved)
        #expect(!file.canRead)
    }

    /// Edits can show the end of the video first. Having read the last frame doesn't mean then that
    /// the other edits were read too.
    @Test func framesMissingInALaterEditAreNoticed() async throws {
        let long = try await TestVideo.make(seconds: 5)
        defer { try? FileManager.default.removeItem(at: long) }
        let composition = try await Exporter.makeComposition(
            asset: AVURLAsset(url: long), ranges: [range(0, 2.2), range(3.2, 5)])
        let video = try await TestVideo.exportWithHeaderFirst(composition, in: folder)
        var data = try Data(contentsOf: video)
        // Edits of 12 bytes each, after the version and count.
        let edits = try #require(data.range(of: Data("elst".utf8))).upperBound + 8
        let version = data[edits - 8], count = Int(data[edits - 1])
        try #require(version == 0 && count >= 2)
        let reversed = (0..<count).reversed().map { data.subdata(in: edits + $0 * 12..<edits + ($0 + 1) * 12) }
        data.replaceSubrange(edits..<edits + count * 12, with: Data(reversed.joined()))
        try data.write(to: video)
        let keyframes = try await scan(video)
        #expect(keyframes.count >= 7)

        try TestVideo.moveFramesPastTheEnd(of: video) { _ in 0 }
        let incomplete = try await incompleteVideo(video)
        expectKeyframes(of: incomplete, among: keyframes)
        let missing = incomplete.missing
        // The first edit shows 1.8 s from the end of the video.
        #expect(missing.count == 1)
        #expect(isApproximately(try #require(missing.first).start.seconds, 1.8, tolerance: 0.04), "\(missing)")
    }

    /// The first keyframe is only shown from its middle on.
    @Test(arguments: [0.51, 0.53])
    func aPartlyShownKeyframeIsKept(start: Double) async throws {
        let long = try await TestVideo.make(seconds: 5)
        defer { try? FileManager.default.removeItem(at: long) }
        let composition = try await Exporter.makeComposition(asset: AVURLAsset(url: long), ranges: [range(start, 5)])
        let video = try await TestVideo.exportWithHeaderFirst(composition, in: folder)
        let keyframes = try await scan(video)
        #expect(keyframes.first == 0)
        try TestVideo.keepFrames(0.6, of: video)
        expectKeyframes(of: try await incompleteVideo(video), among: keyframes)
    }

    /// All frames are there, so only the export would fail.
    @Test(arguments: [true, false])
    func missingSoundIsNoticedAlone(isCompressed: Bool) async throws {
        let original = try await TestVideo.makeWithSound(seconds: 8, compressed: isCompressed, in: folder)
        let video = try await TestVideo.exportWithHeaderFirst(AVURLAsset(url: original), as: .mov, in: folder)
        let keyframes = try await scan(video)
        try TestVideo.moveFramesPastTheEnd(of: video, track: 1) { $0 / 2 }

        let incomplete = try await incompleteVideo(video)
        expect(incomplete.found.keyframes.map(\.seconds), toMatch: keyframes)
        #expect(incomplete.missing.count == 1, "\(incomplete.missing)")
        let part = try #require(incomplete.missing.first)
        #expect(part.start.seconds > 0.5 && part.end.seconds < 7.5, "\(part)")
        let asset = AVURLAsset(url: video), end = CMTime(value: 78, timescale: 10)
        for (i, rest) in [CMTimeRange(start: .zero, end: part.start),
                          CMTimeRange(start: part.end, end: end)].enumerated() {
            try await Exporter.export(asset: asset, timeRange: rest,
                                      to: folder.appendingPathComponent("rest-\(i).mov"), fileType: .mov) { _ in }
        }
        await expectExportToFail(of: video, in: part)
    }

    /// MP4 files don't have the timecode and the chapters anyway.
    @Test(arguments: [1, 2])
    func aVideoIsNotCalledIncompleteForWhatExportsCanLeaveOut(track: Int) async throws {
        let original = try await TestVideo.make(seconds: 4, withTimecode: true, withChapters: true)
        defer { try? FileManager.default.removeItem(at: original) }
        let video = try await TestVideo.exportWithHeaderFirst(AVURLAsset(url: original), as: .mov, in: folder)
        let keyframes = try await scan(video)
        try TestVideo.moveFramesPastTheEnd(of: video, track: track) { _ in 0 }
        await expectExportToFail(of: video, in: range(1, 2))
        #expect(try await scan(video) == keyframes)
        try await Exporter.export(asset: AVURLAsset(url: video), timeRange: range(1, 2),
                                  to: folder.appendingPathComponent("part.mp4"), fileType: .mp4) { _ in }
    }

    /// The timecode and the chapter cover the whole video, but frames are only missing at its end.
    @Test(arguments: [1, 2])
    func whatExportsCanLeaveOutDoesNotCountAsMissing(track: Int) async throws {
        let original = try await TestVideo.make(seconds: 4, withTimecode: true, withChapters: true)
        defer { try? FileManager.default.removeItem(at: original) }
        let video = try await TestVideo.exportWithHeaderFirst(AVURLAsset(url: original), as: .mov, in: folder)
        try TestVideo.moveFramesPastTheEnd(of: video) { $0 - 1 }
        let missing = try await missingRanges(of: video)
        #expect(try #require(missing.first).start.seconds > 1, "\(missing)")

        try TestVideo.moveFramesPastTheEnd(of: video, track: track) { _ in 0 }
        #expect(try await missingRanges(of: video) == missing)
    }

    /// Only MP4 files leave out the timecode of a single segment, and they can't hold ProRes.
    @Test func missingTimecodeCountsIfTheVideoDoesNotFitMP4() async throws {
        let original = try await TestVideo.make(seconds: 2, withTimecode: true, codec: .proRes422)
        defer { try? FileManager.default.removeItem(at: original) }
        let video = try await TestVideo.exportWithHeaderFirst(AVURLAsset(url: original), as: .mov, in: folder)
        let keyframes = try await scan(video)
        try TestVideo.moveFramesPastTheEnd(of: video, track: 1) { _ in 0 }
        await expectExportToFail(of: video, in: range(0.3, 0.6))
        // Merging segments with gaps between them leaves it out, too, so the video isn't called incomplete.
        #expect(try await scan(video) == keyframes)
        try await Exporter.exportMerged(asset: AVURLAsset(url: video), ranges: [range(0, 0.3), range(0.6, 0.9)],
                                        to: folder.appendingPathComponent("merged.mov"), fileType: .mov) { _ in }

        try TestVideo.moveFramesPastTheEnd(of: video) { $0 - 1 }
        let missing = try await missingRanges(of: video)
        #expect(missing.count == 1 && missing.first?.start == .zero, "\(missing)")
    }

    /// Merges leave out timecode, but never chapters.
    @Test func missingChaptersCountIfTheVideoDoesNotFitMP4() async throws {
        let original = try await TestVideo.make(seconds: 2, withChapters: true, codec: .proRes422)
        defer { try? FileManager.default.removeItem(at: original) }
        let video = try await TestVideo.exportWithHeaderFirst(AVURLAsset(url: original), as: .mov, in: folder)
        _ = try await scan(video)
        try TestVideo.moveFramesPastTheEnd(of: video, track: 1) { _ in 0 }
        await expectExportToFail(of: video, in: range(0.3, 0.6))
        #expect(try await !missingRanges(of: video).isEmpty)
    }

    /// No export can leave these out.
    @Test func missingSubtitlesAreNoticed() async throws {
        let original = try await TestVideo.make(seconds: 2, withSubtitles: true)
        defer { try? FileManager.default.removeItem(at: original) }
        let video = try await TestVideo.exportWithHeaderFirst(AVURLAsset(url: original), as: .mov, in: folder)
        let keyframes = try await scan(video)
        try TestVideo.moveFramesPastTheEnd(of: video, track: 1) { _ in 0 }
        let incomplete = try await incompleteVideo(video)
        #expect(incomplete.found.keyframes.map(\.seconds) == keyframes)
        #expect(!incomplete.missing.isEmpty)
    }

    /// Exports then also read the four packets before the first one.
    @Test func opusSoundCanBeExportedFromTheEndOfAMissingPart() async throws {
        let video = try await TestVideo.makeWithSound(seconds: 8, compressed: true, codec: kAudioFormatOpus, in: folder)
        try TestVideo.requireEarlierPackets(4, in: video)
        try TestVideo.moveFramesPastTheEnd(of: video, track: 1) { $0 / 2 }
        let end = try #require(try await missingRanges(of: video).last).end
        #expect(end.seconds < 7.5)
        try await Exporter.export(asset: AVURLAsset(url: video),
                                  timeRange: CMTimeRange(start: end, end: CMTime(value: 78, timescale: 10)),
                                  to: folder.appendingPathComponent("rest.mov"), fileType: .mov) { _ in }
    }

    /// Compressed sound needs what comes right before it, too.
    @Test func soundCanBeExportedFromTheEndOfAMissingPart() async throws {
        let original = try await TestVideo.makeWithSound(seconds: 8, compressed: true, in: folder)
        let video = try await TestVideo.exportWithHeaderFirst(AVURLAsset(url: original), in: folder)
        try TestVideo.moveFramesPastTheEnd(of: video) { _ in 0 }
        try TestVideo.moveFramesPastTheEnd(of: video, track: 1) { $0 / 2 }

        let missing = try await missingRanges(of: video)
        #expect(missing.count == 2, "\(missing)")
        let end = try #require(missing.last).end
        #expect(end.seconds < 7.5)
        for milliseconds in [0, 5, 10, 20] as [Int64] {
            let start = end + CMTime(value: milliseconds, timescale: 1000)
            try await Exporter.export(asset: AVURLAsset(url: video),
                                      timeRange: CMTimeRange(start: start, end: CMTime(value: 78, timescale: 10)),
                                      to: folder.appendingPathComponent("rest-\(milliseconds).mov"),
                                      fileType: .mov) { _ in }
        }
    }

    /// An edit list can shift the sound a little. The export reads some of it after the end then.
    @Test func aCutVideoCanBeExportedUpToMissingSound() async throws {
        let original = try await TestVideo.makeWithSound(seconds: 8, compressed: true, in: folder)
        let composition = try await Exporter.makeComposition(asset: AVURLAsset(url: original),
                                                             ranges: [range(0.31, 3), range(4.17, 7.5)])
        let video = try await TestVideo.exportWithHeaderFirst(composition, as: .mov, in: folder)
        try TestVideo.moveFramesPastTheEnd(of: video, track: 1) { $0 / 2 }
        let start = try #require(try await missingRanges(of: video).first).start
        #expect(start.seconds > 0.5)
        try await exportUpTo(start, of: video)
    }

    /// The first packet lasts longer if there is a gap in the sound after it.
    @Test func aLongFirstPacketDoesNotMakeMoreSoundMissing() async throws {
        let original = try await TestVideo.makeWithSound(seconds: 8, compressed: true, in: folder)
        let video = folder.appendingPathComponent("long.mov")
        var starts: [Double] = []
        for length in [1024, 10_240] as [UInt32] {
            try? FileManager.default.removeItem(at: video)
            try await Exporter.export(asset: AVURLAsset(url: original), timeRange: nil, to: video, fileType: .mov) { _ in }
            try TestVideo.changePacket(isFirst: true, of: video, to: length)
            try TestVideo.moveFramesPastTheEnd(of: video, track: 1) { $0 / 2 }
            starts.append(try #require(try await missingRanges(of: video).first).start.seconds)
        }
        // All later packets come later by as much.
        #expect(isApproximately(starts[1] - starts[0], 9216.0 / 44_100, tolerance: 0.001), "\(starts)")
    }

    /// The system passes on any sample rate that a damaged file claims. Only with 0, it leaves out the track.
    @Test(arguments: [1e12, .infinity, .nan, -44_100])
    func missingSoundIsFoundWhateverItsSampleRate(rate: Double) async throws {
        func bytes(_ rate: Double) -> Data { withUnsafeBytes(of: rate.bitPattern.bigEndian) { Data($0) } }
        let video = try await TestVideo.makeWithSound(seconds: 2, compressed: false, in: folder)
        var data = try Data(contentsOf: video)
        let header = try #require(data.range(of: Data("moov".utf8), options: .backwards))
        let location = try #require(data.range(of: bytes(44_100), in: header.upperBound..<data.count))
        data.replaceSubrange(location, with: bytes(rate))
        try data.write(to: video)
        try TestVideo.moveFramesPastTheEnd(of: video, track: 1) { $0 - 1 }
        #expect(try await !missingRanges(of: video).isEmpty)
    }

    /// The last packet of sound can be shorter than the others. What the export reads isn't.
    @Test(arguments: [7.1, 7.5])
    func aShortLastPacketDoesNotHideMissingSound(end: Double) async throws {
        let original = try await TestVideo.makeWithSound(seconds: 8, compressed: true, in: folder)
        let composition = try await Exporter.makeComposition(asset: AVURLAsset(url: original),
                                                             ranges: [range(0.31, 3), range(4.17, end)])
        let video = folder.appendingPathComponent("cut.mov")
        try await Exporter.export(asset: composition, timeRange: nil, to: video, fileType: .mov) { _ in }
        try TestVideo.changePacket(isFirst: false, of: video, to: 100)
        try TestVideo.moveFramesPastTheEnd(of: video, track: 1) { $0 - 1 }
        let start = try #require(try await missingRanges(of: video).first).start
        try await exportUpTo(start, of: video)
    }

    /// The frames of a reference movie are in other files. Only the first one was cut off.
    @Test func framesMissingInOneOfSeveralFilesAreNoticed() async throws {
        let movie = AVMutableMovie()
        movie.timescale = 600
        var target: AVMutableMovieTrack?
        var parts: [(url: URL, asset: AVURLAsset)] = []
        for (i, name) in ["first", "second"].enumerated() {
            let subfolder = folder.appendingPathComponent(name)
            try FileManager.default.createDirectory(at: subfolder, withIntermediateDirectories: false)
            let part = try await TestVideo.exportWithHeaderFirst(AVURLAsset(url: source), as: .mov, in: subfolder)
            let asset = AVURLAsset(url: part)
            let track = try #require(try await asset.loadTracks(withMediaType: .video).first)
            target = target ?? movie.addMutableTrack(withMediaType: .video, copySettingsFrom: track)
            try target?.insertTimeRange(range(0, 2), of: track, at: CMTime(value: Int64(i) * 2, timescale: 1),
                                        copySampleData: false)
            parts.append((part, asset))
        }
        let reference = folder.appendingPathComponent("reference.mov")
        try movie.writeHeader(to: reference, fileType: .mov, options: .truncateDestinationToMovieHeaderOnly)
        #expect(try await scan(reference).count >= 8)

        try TestVideo.keepFrames(0.6, of: parts[0].url)
        let missing = try await missingRanges(of: reference)
        #expect(missing.count == 1)
        let part = try #require(missing.first)
        #expect(part.start.seconds > 0.5 && part.start.seconds < 2, "\(missing)")
        #expect(isApproximately(part.end.seconds, 2, tolerance: 0.05), "\(missing)")
    }

    /// The last frame is there, but not those that are stored after it.
    @Test func framesMissingBeforeTheLastOneAreNoticed() async throws {
        let long = try await TestVideo.make(seconds: 5)
        defer { try? FileManager.default.removeItem(at: long) }
        let video = try await TestVideo.exportWithHeaderFirst(AVURLAsset(url: long), in: folder)
        try TestVideo.moveFramesPastTheEnd(of: video) { $0 / 2 }
        let missing = try await missingRanges(of: video)
        #expect(missing.count == 1)
        let part = try #require(missing.first)
        #expect(part.start.seconds > 0.5 && part.end.seconds < 4.9, "\(missing)")
    }

    @Test(arguments: [(0, 100, false), (90, 10, false), (90, 11, true), (101, 0, true), (-1, 0, false),
                      (.min, 10, false), (10, .min, false), (.max, .max, true)] as [(Int64, Int64, Bool)])
    func aFrameIsMissingIfTheFileEndsBeforeIt(offset: Int64, length: Int64, isMissing: Bool) {
        let location = AVSampleCursorStorageRange(offset: offset, length: length)
        #expect(KeyframeScanner.isMissing(location, fileSize: 100) == isMissing)
    }

    /// What is missing in the others is still found.
    @Test func framesInAFileThatIsGoneAreMissing() async throws {
        let movie = AVMutableMovie()
        movie.timescale = 600
        var target: AVMutableMovieTrack?
        var parts: [(url: URL, asset: AVURLAsset)] = []
        for (i, name) in ["first", "second"].enumerated() {
            let subfolder = folder.appendingPathComponent(name)
            try FileManager.default.createDirectory(at: subfolder, withIntermediateDirectories: false)
            let part = try await TestVideo.exportWithHeaderFirst(AVURLAsset(url: source), as: .mov, in: subfolder)
            let asset = AVURLAsset(url: part)
            let track = try #require(try await asset.loadTracks(withMediaType: .video).first)
            target = target ?? movie.addMutableTrack(withMediaType: .video, copySettingsFrom: track)
            try target?.insertTimeRange(range(0, 2), of: track, at: CMTime(value: Int64(i) * 2, timescale: 1),
                                        copySampleData: false)
            parts.append((part, asset))
        }
        let reference = folder.appendingPathComponent("reference.mov")
        try movie.writeHeader(to: reference, fileType: .mov, options: .truncateDestinationToMovieHeaderOnly)
        try FileManager.default.removeItem(at: parts[0].url)
        try TestVideo.keepFrames(0.6, of: parts[1].url)
        let missing = try await missingRanges(of: reference)
        #expect(missing.count == 2, "\(missing)")
        #expect(missing.first.map { isApproximately($0.start.seconds, 0, tolerance: 0.05) } == true, "\(missing)")
        #expect(missing.last.map { isApproximately($0.end.seconds, 4, tolerance: 0.05) } == true, "\(missing)")
    }

    /// As when the disk of a reference movie's other files was renamed or disconnected.
    @Test func filesWhoseFolderIsGoneAreNotCalledMissing() throws {
        let file = KeyframeScanner.SourceFile(of: AVURLAsset(url: try copyOfSource()), staysOpen: true)
        #expect(try file.size(of: folder.appendingPathComponent("gone.mov")) == 0)
        #expect(throws: (any Error).self) { try file.size(of: folder.appendingPathComponent("Media/gone.mov")) }
    }

    /// The asset goes on with the file that it opened.
    @Test func aFileThatIsReplacedDuringTheScanKeepsItsSize() throws {
        let video = try copyOfSource()
        let size = UInt64(try Data(contentsOf: video).count)
        let file = KeyframeScanner.SourceFile(of: AVURLAsset(url: video), staysOpen: true)
        try Data("smaller".utf8).write(to: video, options: .atomic)
        #expect(try file.size(of: nil) == size)
        #expect(try file.size(of: video) == size)
    }

    /// The same while a download goes on.
    @Test func aFileThatGrowsDuringTheScanHasItsNewSize() throws {
        let video = try copyOfSource()
        let size = UInt64(try Data(contentsOf: video).count)
        let file = KeyframeScanner.SourceFile(of: AVURLAsset(url: video), staysOpen: true)
        let handle = try FileHandle(forWritingTo: video)
        defer { try? handle.close() }
        try handle.seekToEnd()
        try handle.write(contentsOf: Data(count: 100))
        #expect(try file.size(of: nil) == size + 100)
    }

    /// The reader may stop without an error there too.
    @Test func aVideoThatIsGoneIsNotCalledIncomplete() async throws {
        let video = try await TestVideo.exportWithHeaderFirst(AVURLAsset(url: source), in: folder)
        try TestVideo.keepFrames(0.6, of: video)
        let asset = AVURLAsset(url: video)
        let track = try #require(try await asset.loadTracks(withMediaType: .video).first)
        try FileManager.default.removeItem(at: video)
        do {
            _ = try await KeyframeScanner.scan(asset: asset, track: track)
            Issue.record("Scanned without the file")
        } catch {
            #expect(!(error is KeyframeScanner.IncompleteVideo))
        }
    }

    /// Some frames shown after the missing one are stored before it, and can't be exported alone.
    @Test func theVideoCanBeExportedFromTheEndOfAMissingPart() async throws {
        let original = try await TestVideo.make(seconds: 2, frameTimes: (0..<60).map { $0 * 20 })
        defer { try? FileManager.default.removeItem(at: original) }
        let samples = try await TestVideo.samples(of: original, .video)
        let video = folder.appendingPathComponent("groups.mov")
        try await TestVideo.write(samples, to: video, groupDuration: CMTime(value: 1, timescale: 30))
        let times = samples.map(\.presentationTimeStamp.seconds)
        let keyframes = try await scan(video)
        // The last frame stored before a later keyframe, if another is shown after it.
        let (index, keyframe) = try #require(keyframes.dropFirst().lazy.compactMap { keyframe -> (Int, Double)? in
            guard let next = times.firstIndex(where: { isApproximately($0, keyframe) }),
                  let latest = times[..<next].max(), times[next - 1] < latest - 0.01 else { return nil }
            return (next - 1, keyframe)
        }.first)
        try TestVideo.moveFramesPastTheEnd(of: video) { count in
            #expect(count == samples.count)
            return index
        }
        let end = try #require(try await missingRanges(of: video).first).end
        #expect(isApproximately(end.seconds, keyframe), "\(end.seconds), \(keyframe)")
        try await Exporter.export(asset: AVURLAsset(url: video), timeRange: CMTimeRange(start: end, end: range(0, 2).end),
                                  to: folder.appendingPathComponent("rest.mov"), fileType: .mov) { _ in }
    }

    @Test func aMissingLastFrameWithoutADurationIsNoticed() async throws {
        let original = try await TestVideo.make(seconds: 2, frameTimes: (0..<59).map { $0 * 20 }, keepsFrameOrder: true)
        defer { try? FileManager.default.removeItem(at: original) }
        let video = try await TestVideo.exportWithHeaderFirst(AVURLAsset(url: original), in: folder)
        try TestVideo.removeLastDuration(of: video)
        #expect(try await !scan(video).isEmpty)
        let data = try Data(contentsOf: video)
        try await TestVideo.damage(video, 1.93..<2)
        #expect(isApproximately(try #require(try await result(video).damaged.first).start.seconds, 58.0 / 30))
        try data.dropLast(5).write(to: video)
        let missing = try await missingRanges(of: video)
        #expect(missing.count == 1)
        #expect(isApproximately(try #require(missing.first).start.seconds, 58.0 / 30), "\(missing)")
    }

    /// The reader returns no frames for such an edit, but it can be exported.
    @Test func aVideoThatOnlyShowsOneFrameCanBeScanned() async throws {
        let video = try await TestVideo.exportWithHeaderFirst(AVURLAsset(url: source), in: folder)
        try TestVideo.stopLastEdit(of: video)
        #expect(try await scan(video) == [0])
    }

    @Test func aKeyframeWithoutADurationThatStaysOnScreenIsFound() async throws {
        let original = try await TestVideo.make(seconds: 2, frameTimes: (0..<59).map { $0 * 20 }, keepsFrameOrder: true,
                                                codec: .proRes422)
        defer { try? FileManager.default.removeItem(at: original) }
        let video = try await TestVideo.exportWithHeaderFirst(AVURLAsset(url: original), as: .mov, in: folder)
        let last = try #require(try await TestVideo.samples(of: video, .video).last).presentationTimeStamp
        try TestVideo.removeLastDuration(of: video)
        try TestVideo.stopLastEdit(of: video, at: last)
        #expect(try await scan(video) == [0])
    }

    @Test func anOpenKeyframeThatStaysOnScreenIsFound() async throws {
        let video = try TestVideo.makeWithOpenKeyframes(in: folder)
        let keyframes = try await TestVideo.samples(of: video, .video).filter {
            !($0.sampleAttachments[0][.notSync] as? Bool ?? false)
        }
        for (keyframe, isOpen) in zip(keyframes, [false, true, true]) {
            try TestVideo.stopLastEdit(of: video, at: keyframe.presentationTimeStamp)
            let found = try await result(video)
            #expect(found.keyframes == [.zero])
            #expect(found.openKeyframes == (isOpen ? [.zero] : []))
        }
    }

    /// The reader leaves out such an edit after others, too.
    @Test func aKeyframeThatStaysOnScreenIsFound() async throws {
        let composition = try await Exporter.makeComposition(asset: AVURLAsset(url: source),
                                                             ranges: [range(0.2, 0.7), range(1.2, 1.9)])
        let video = folder.appendingPathComponent("cut.mov")
        try await Exporter.export(asset: composition, timeRange: nil, to: video, fileType: .mov) { _ in }
        try TestVideo.stopLastEdit(of: video)
        expect(try await scan(video), toMatch: [0.3, 0.5])
    }

    @Test func openKeyframesAreFound() async throws {
        let open = try await result(TestVideo.makeWithOpenKeyframes(in: folder))
        #expect(open.keyframes.count == 3)
        #expect(open.openKeyframes == Array(open.keyframes.dropFirst()))
        // Reordered frames alone don't matter.
        let video = try await TestVideo.make(seconds: 2, frameTimes: (0..<60).map { $0 * 20 })
        defer { try? FileManager.default.removeItem(at: video) }
        #expect(try await result(video).openKeyframes.isEmpty)
        #expect(try await result(source).openKeyframes.isEmpty)
    }

    @Test func firstKeyframeIsAtZero() async throws {
        let keyframes = try await scan()
        #expect(isApproximately(try #require(keyframes.first), 0, tolerance: 0.001))
    }

    @Test func findsKeyframesAtLeastEveryHalfSecond() async throws {
        let keyframes = try await scan()
        #expect(keyframes.count >= 4)
        for (a, b) in zip(keyframes, keyframes.dropFirst()) {
            #expect(b - a <= 0.5 + 0.001)
        }
    }

    @Test func keyframesAreSortedAndInsideTheVideo() async throws {
        let keyframes = try await scan()
        #expect(keyframes == keyframes.sorted())
        #expect(keyframes.allSatisfy { $0 >= 0 && $0 < 2 })
    }
}
