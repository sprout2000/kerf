import AppKit
import AVFoundation
import Foundation
import os
import Testing
@testable import Kerf

struct ExporterFileTypeTests {
    @Test(arguments: [
        ("clip.mov", AVFileType.mov, "mov"),
        ("clip.MP4", AVFileType.mp4, "mp4"),
        ("clip.m4v", AVFileType.m4v, "m4v"),
        ("clip.mkv", AVFileType.mov, "mov"),
    ])
    func sameAsSourceFollowsExtension(name: String, type: AVFileType, ext: String) {
        let result = Exporter.fileType(for: .source, source: URL(fileURLWithPath: "/tmp/\(name)"))
        #expect(result.0 == type)
        #expect(result.1 == ext)
    }

    @Test func explicitContainersIgnoreSourceExtension() {
        let source = URL(fileURLWithPath: "/tmp/clip.m4v")
        #expect(Exporter.fileType(for: .mov, source: source).0 == .mov)
        #expect(Exporter.fileType(for: .mp4, source: source).0 == .mp4)
    }

    @Test func unsupportedFileTypeErrorNamesTheFormat() {
        let message = ExportError.unsupportedFileType(.mp4).errorDescription ?? ""
        #expect(message.contains("MP4"))
    }
}

struct ExporterUniqueURLTests {
    @Test func returnsPlainNameWhenFree() throws {
        let folder = try TestVideo.makeTemporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }

        let url = Exporter.uniqueURL(in: folder, baseName: "clip", ext: "mov")
        #expect(url.lastPathComponent == "clip.mov")
    }

    @Test func appendsNumberWhenNameIsTaken() throws {
        let folder = try TestVideo.makeTemporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }

        FileManager.default.createFile(atPath: folder.appendingPathComponent("clip.mov").path, contents: Data())
        FileManager.default.createFile(atPath: folder.appendingPathComponent("clip 2.mov").path, contents: Data())

        let url = Exporter.uniqueURL(in: folder, baseName: "clip", ext: "mov")
        #expect(url.lastPathComponent == "clip 3.mov")
    }

    @Test func aBrokenSymbolicLinkTakesItsName() throws {
        let folder = try TestVideo.makeTemporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        try FileManager.default.createSymbolicLink(atPath: folder.appendingPathComponent("clip.mov").path,
                                                   withDestinationPath: "/nonexistent")

        let url = Exporter.uniqueURL(in: folder, baseName: "clip", ext: "mov")
        #expect(url.lastPathComponent == "clip 2.mov")
    }

    /// Many network drives allow only 255 bytes. Local disks keep as much of a name as they can.
    @Test(arguments: ["a", "あ", "が", "😀"], [false, true])
    func longNamesUseTheSpaceThereIs(character: String, isOnNetwork: Bool) {
        // As it's saved: “が” takes two characters then.
        func length(_ s: String) -> Int {
            let saved = s.decomposedStringWithCanonicalMapping
            return isOnNetwork ? saved.utf8.count : saved.utf16.count
        }
        let long = String(repeating: character, count: 255)
        let name = Exporter.fileName(long, suffix: "-stamp.mov", isOnNetwork: isOnNetwork)
        #expect(name.hasPrefix(character) && name.hasSuffix(character + "-stamp.mov"))
        #expect(length(name) <= 255)
        #expect(length(name) + length(character) > 255)
        #expect(Exporter.fileName("clip", suffix: ".mov", isOnNetwork: isOnNetwork) == "clip.mov")
    }

    @Test(arguments: ["a", "が", "😀"])
    func longNamesAreShortenedToFit(character: String) throws {
        let folder = try TestVideo.makeTemporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let long = String(repeating: character, count: 250 / character.utf16.count)

        for ending in ["-stamp.mov", "-stamp 2.mov"] {
            let url = Exporter.uniqueURL(in: folder, baseName: long, suffix: "-stamp", ext: "mov")
            #expect(url.lastPathComponent.hasPrefix(character) && url.lastPathComponent.hasSuffix(ending))
            try Data().write(to: url)
        }
    }
}

/// End-to-end tests that write a real video and export it without re-encoding.
final class ExporterExportTests {
    let source: URL
    let folder: URL

    init() async throws {
        source = try await TestVideo.make(seconds: 2)
        folder = try TestVideo.makeTemporaryFolder()
    }

    deinit {
        try? FileManager.default.removeItem(at: source)
        try? FileManager.default.removeItem(at: folder)
    }

    @Test func exportsSingleRangeWithoutReencoding() async throws {
        let output = folder.appendingPathComponent("single.mov")
        try await Exporter.export(asset: AVURLAsset(url: source), timeRange: range(0.5, 1.5),
                                  to: output, fileType: .mov) { _ in }

        // Nothing else is left behind either.
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path) == ["single.mov"])
        #expect(isApproximately(try await TestVideo.duration(of: output), 1.0, tolerance: 0.1))
        #expect(try await TestVideo.videoCodec(of: output) == kCMVideoCodecType_H264)
    }

    @Test func exportsToMP4() async throws {
        let output = folder.appendingPathComponent("single.mp4")
        try await Exporter.export(asset: AVURLAsset(url: source), timeRange: range(0, 1),
                                  to: output, fileType: .mp4) { _ in }
        #expect(isApproximately(try await TestVideo.duration(of: output), 1.0, tolerance: 0.1))
    }

    @Test func reportsProgressUpToCompletion() async throws {
        let output = folder.appendingPathComponent("progress.mov")
        let recorder = ProgressRecorder()
        try await Exporter.export(asset: AVURLAsset(url: source), timeRange: nil,
                                  to: output, fileType: .mov) { recorder.record($0) }
        #expect(recorder.last == 1)
    }

    @Test func compositionPlaysRangesBackToBack() async throws {
        let asset = AVURLAsset(url: source)
        let composition = try await Exporter.makeComposition(asset: asset,
                                                             ranges: [range(0, 0.5), range(1, 1.5)])
        #expect(isApproximately(composition.duration.seconds, 1.0, tolerance: 0.05))
        #expect(composition.tracks(withMediaType: .video).count == 1)
    }

    @Test func mergedExportHasCombinedDuration() async throws {
        let asset = AVURLAsset(url: source)
        let composition = try await Exporter.makeComposition(asset: asset,
                                                             ranges: [range(0, 0.5), range(1, 1.5)])
        let output = folder.appendingPathComponent("merged.mov")
        try await Exporter.export(asset: composition, timeRange: nil, to: output, fileType: .mov) { _ in }
        #expect(isApproximately(try await TestVideo.duration(of: output), 1.0, tolerance: 0.1))
    }

    /// Files store how long a text is shown in 32 bits. In the finest scales, that's only a few seconds.
    @Test(arguments: [CMTimeScale(10_000_000), 1_000_000_000], [AVFileType.mov, .mp4])
    func longSubtitlesFitAFineTimeScale(scale: CMTimeScale, type: AVFileType) async throws {
        let frames = try await TestVideo.make(seconds: 600, frameDuration: CMTime(value: 1, timescale: 1),
                                              withSubtitles: true)
        defer { try? FileManager.default.removeItem(at: frames) }
        let video = folder.appendingPathComponent("fine.mov")
        try await TestVideo.combine([(frames, .video), (frames, .text)], to: video) { i, track in
            if i == 0 { track.naturalTimeScale = scale }
        }
        let asset = AVURLAsset(url: video)
        try #require(try await asset.loadTracks(withMediaType: .video)[0].load(.naturalTimeScale) == scale)

        let output = folder.appendingPathComponent("merged.\(type == .mov ? "mov" : "mp4")")
        try await Exporter.exportMerged(asset: asset, ranges: [range(0, 500), range(510, 600)],
                                        to: output, fileType: type) { _ in }

        for track in try await AVURLAsset(url: output).load(.tracks) {
            let end = try await track.load(.timeRange).end.seconds
            #expect(isApproximately(end, 590), "\(track.mediaType)")
        }
        let shown = try await TestVideo.samples(of: output, .text).map(\.outputDuration.seconds).reduce(0, +)
        #expect(isApproximately(shown, 590))
    }

    /// The same goes for pictures of another video track, such as those of chapters.
    @Test(arguments: [AVFileType.mov, .mp4])
    func aLongPictureBesideAVideoWithAFineTimeScaleCanBeMerged(type: AVFileType) async throws {
        let video = try await TestVideo.make(seconds: 2)
        let picture = try await TestVideo.make(seconds: 3000, frameTimes: [0], keepsFrameOrder: true)
        defer { for url in [video, picture] { try? FileManager.default.removeItem(at: url) } }
        let source = folder.appendingPathComponent("source.mov")
        try await TestVideo.combine([(video, .video), (picture, .video)], to: source) { index, track in
            if index == 0 { track.naturalTimeScale = 1_000_000 }
        }
        let asset = AVURLAsset(url: source)
        let tracks = try await asset.loadTracks(withMediaType: .video)
        try #require(tracks.count == 2)
        try #require(try await tracks[0].load(.naturalTimeScale) == 1_000_000)

        let output = folder.appendingPathComponent("merged.\(type == .mov ? "mov" : "mp4")")
        try await Exporter.exportMerged(asset: asset, ranges: [range(0, 1), range(1.5, 3000)], to: output,
                                        fileType: type) { _ in }
        #expect(isApproximately(try await TestVideo.duration(of: output), 2999.5, tolerance: 0.1))
        #expect(try await AVURLAsset(url: output).loadTracks(withMediaType: .video).count == 2)
    }

    /// In the scale of this video, 32 bits hold less than seven hours.
    @Test func aSubtitleForManyHoursCanBeMerged() async throws {
        let hours = 7.0
        let frames = try await TestVideo.make(seconds: hours * 3600,
                                              frameTimes: (0..<Int64(hours * 6)).map { $0 * 600 * 600 },
                                              keepsFrameOrder: true, withSubtitles: true)
        defer { try? FileManager.default.removeItem(at: frames) }
        let video = folder.appendingPathComponent("long.mov")
        try await TestVideo.combine([(frames, .video), (frames, .text)], to: video) { i, track in
            if i == 0 { track.naturalTimeScale = 90_000 }
        }
        let output = folder.appendingPathComponent("merged.mov")
        try await Exporter.exportMerged(asset: AVURLAsset(url: video), ranges: [range(0, 12_000), range(12_600, 25_200)],
                                        to: output, fileType: .mov) { _ in }
        let text = try #require(try await AVURLAsset(url: output).loadTracks(withMediaType: .text).first)
        #expect(isApproximately(try await text.load(.timeRange).end.seconds, 24_600))
    }

    /// The frames don't start at multiples of 1/600 s.
    @Test(arguments: [CMTimeScale(48), 90, 144], [AVFileType.mov, .mp4])
    func manyCutsStayExact(fps: CMTimeScale, type: AVFileType) async throws {
        let frames = try await TestVideo.make(seconds: 2, frameDuration: CMTime(value: 1, timescale: fps),
                                              withSubtitles: true)
        defer { try? FileManager.default.removeItem(at: frames) }
        let sound = folder.appendingPathComponent("sound.caf")
        try TestVideo.writeSilence(seconds: 2, to: sound)
        let video = folder.appendingPathComponent("many cuts.mov")
        try await TestVideo.combine([(frames, .video), (sound, .audio), (frames, .text)], to: video) { i, track in
            if i == 0 { track.naturalTimeScale = fps }
        }

        let asset = AVURLAsset(url: video)
        try #require(try await asset.loadTracks(withMediaType: .video)[0].load(.naturalTimeScale) == fps)

        var ranges: [CMTimeRange] = []
        var next: Int64 = 0
        while next + 6 < 2 * Int64(fps) {
            // Pieces of 2, 3 and 5 frames, without the frame between them.
            let count: Int64 = [2, 3, 5][ranges.count % 3]
            ranges.append(CMTimeRange(start: CMTime(value: next, timescale: fps),
                                      duration: CMTime(value: count, timescale: fps)))
            next += count + 1
        }
        let output = folder.appendingPathComponent("merged.\(type == .mov ? "mov" : "mp4")")
        try await Exporter.exportMerged(asset: asset, ranges: ranges, to: output, fileType: type) { _ in }

        let expected = ranges.map(\.duration.seconds).reduce(0, +)
        let tracks = try await AVURLAsset(url: output).load(.tracks)
        #expect(tracks.map(\.mediaType) == [.video, .audio, .text])
        for track in tracks {
            let end = try await track.load(.timeRange).end.seconds
            #expect(isApproximately(end, expected, tolerance: 0.0001), "\(track.mediaType)")
            for segment in try await track.load(.segments) {
                let start = segment.timeMapping.target.start.seconds * Double(fps)
                #expect(isApproximately(start, start.rounded()), "\(track.mediaType) at \(start) frames")
            }
        }
    }

    /// Such as one with images of chapters.
    @Test func aDisabledTrackBeforeTheVideoDoesNotSetTheTimeScale() async throws {
        let images = try await TestVideo.make(seconds: 2, frameDuration: CMTime(value: 1, timescale: 1), codec: .jpeg)
        let frames = try await TestVideo.make(seconds: 2, frameDuration: CMTime(value: 1001, timescale: 24_000))
        defer { [images, frames].forEach { try? FileManager.default.removeItem(at: $0) } }
        let video = folder.appendingPathComponent("images first.mov")
        try await TestVideo.combine([(images, .video), (frames, .video)], to: video) { i, track in
            track.isEnabled = i == 1
            track.naturalTimeScale = i == 1 ? 24_000 : 600
        }
        let asset = AVURLAsset(url: video)
        let tracks = try await asset.loadTracks(withMediaType: .video)
        try #require(try await tracks[0].load(.isEnabled) == false)
        try #require(try await tracks[1].load(.naturalTimeScale) == 24_000)
        let composition = try await Exporter.makeComposition(asset: asset, ranges: [range(0, 0.5), range(1, 1.5)])
        #expect(composition.tracks(withMediaType: .video)[1].naturalTimeScale == 72_000)
    }

    /// In the still part of `TestVideo.makeStill`.
    private let cutsWithinAFrame = [range(0, 1.1), range(1.4, 2.4), range(2.5, 5.3)]

    /// Merges the segments of `cutsWithinAFrame`, and counts how often they were exported for that.
    private func exportCounting(_ asset: AVURLAsset, copy: AVURLAsset? = nil, to output: URL,
                                _ fileType: AVFileType = .mov, placements: [Exporter.CutPlacement],
                                progress: @escaping @Sendable (Double) -> Void = { _ in })
        async throws -> (merged: Exporter.MergedExport, count: Int) {
        let count = OSAllocatedUnfairLock(initialState: 0)
        let merged = try await Exporter.exportMerged(
            asset: asset, copy: copy, ranges: cutsWithinAFrame, to: output, fileType: fileType,
            placements: placements,
            makeWorkFolder: { url in
                count.withLock { $0 += 1 }
                return try WorkFolders().make(for: url)
            }, progress: progress)
        return (merged, count.withLock { $0 })
    }

    /// Leaves a gap if the pieces stay where they are, as the frames after a cut come from the same track as
    /// those before it. Returns how often the video was exported.
    private func exportWithGap(_ video: URL, to output: URL, _ fileType: AVFileType = .mov,
                               placements: [Exporter.CutPlacement]) async throws -> Int {
        let asset = AVURLAsset(url: video)
        return try await exportCounting(asset, copy: asset, to: output, fileType, placements: placements).count
    }

    /// Expects the merged segments of `cutsWithinAFrame`.
    private func expectNoGap(in output: URL, of video: URL) async throws {
        let segments = try await AVURLAsset(url: output).loadTracks(withMediaType: .video)[0].load(.segments)
        #expect(segments.filter(\.isEmpty).isEmpty)
        // The second segment starts at 1.1 s, the third one at 2.1 s.
        for (time, original) in [(1, 1), (1.5, 1.8), (2.5, 2.9), (4.5, 4.9)] {
            try await expectSameFrame(in: output, at: time, as: video, at: original)
        }
    }

    @Test func anExportWithAGapIsMadeAgain() async throws {
        let still = try await TestVideo.makeStill()
        defer { try? FileManager.default.removeItem(at: still) }
        let output = folder.appendingPathComponent("again.mov")
        await #expect(throws: ExportError.self) {
            _ = try await exportWithGap(still, to: output, placements: [.unchanged])
        }
        #expect(!FileManager.default.fileExists(atPath: output.path))

        #expect(try await exportWithGap(still, to: output, placements: [.unchanged, .frameEnd]) == 2)
        try await expectNoGap(in: output, of: still)
    }

    /// Where work folders can't be removed, a merge leaves only one, however often it has to try.
    @Test func furtherAttemptsUseTheSameWorkFolder() async throws {
        let still = try await TestVideo.makeStill()
        defer { try? FileManager.default.removeItem(at: still) }
        let volume = folder.appendingPathComponent("volume")
        defer { try? hdiutil("detach", volume.path, "-force") }
        let exports = try await BlockingIO.runToEnd { [folder] in try attachDiskWithoutRemoval(at: volume, in: folder) }
        let output = exports.appendingPathComponent("merged.mov")
        #expect(try await exportWithGap(still, to: output, placements: [.unchanged, .frameEnd]) == 2)
        #expect(try FileManager.default.contentsOfDirectory(atPath: exports.path).count == 2)
    }

    @Test func theProgressNeverGoesBack() async throws {
        let still = try await TestVideo.makeStill()
        defer { try? FileManager.default.removeItem(at: still) }
        let asset = AVURLAsset(url: still)
        let progress = ProgressRecorder()
        let count = try await exportCounting(asset, copy: asset, to: folder.appendingPathComponent("progress.mov"),
                                             placements: [.unchanged, .frameEnd], progress: { progress.record($0) }).count
        #expect(count == 2)
        #expect(progress.all == progress.all.sorted(), "\(progress.all)")
        // The second attempt starts at a half, and leaves room for another one. The video is too short to
        // tell from the values in between.
        #expect(progress.all.contains(0.75), "\(progress.all)")
        #expect(progress.last == 1)
    }

    /// The images are a second video track, which is disabled.
    @Test(arguments: [(AVFileType.mov, "mov"), (.mp4, "mp4"), (.m4v, "m4v")])
    func chapterImagesAreKeptAndTheVideoIsStillChecked(type: AVFileType, ext: String) async throws {
        let still = try await TestVideo.makeStill()
        defer { try? FileManager.default.removeItem(at: still) }
        let images = try await TestVideo.make(seconds: 5, frameDuration: CMTime(value: 1, timescale: 1), codec: .jpeg)
        defer { try? FileManager.default.removeItem(at: images) }
        let video = folder.appendingPathComponent("images.mov")
        try await TestVideo.combine([(still, .video), (images, .video)], to: video) { i, track in
            track.isEnabled = i == 0
        }
        let movie = AVMutableMovie(url: video)
        let tracks = try await movie.loadTracks(withMediaType: .video)
        try #require(tracks.count == 2)
        tracks[0].addTrackAssociation(to: tracks[1], type: .chapterList)
        try movie.writeHeader(to: video, fileType: .mov, options: .addMovieHeaderToDestination)

        let output = folder.appendingPathComponent("merged.\(ext)")
        #expect(try await exportWithGap(video, to: output, type, placements: [.unchanged, .frameEnd]) == 2)
        // Tracks don't keep their asset alive, and need it to find each other.
        let merged = AVURLAsset(url: output)
        let exported = try await merged.loadTracks(withMediaType: .video)
        try #require(exported.count == 2)
        #expect(try await exported[0].load(.isEnabled))
        #expect(try await !exported[1].load(.isEnabled))
        let chapters = try await exported[0].loadAssociatedTracks(ofType: .chapterList)
        #expect(chapters.map(\.trackID) == [exported[1].trackID])
        withExtendedLifetime(merged) {}
        try await expectNoGap(in: output, of: still)
    }

    /// Nobody sees them there, and another attempt to join the segments could be worse for the video itself.
    @Test func gapsAndEarlyFramesInADisabledTrackDoNotCount() async throws {
        let still = try await TestVideo.makeStill()
        defer { try? FileManager.default.removeItem(at: still) }
        let shown = try await TestVideo.make(seconds: 6)
        defer { try? FileManager.default.removeItem(at: shown) }
        let video = folder.appendingPathComponent("alternate.mov")
        try await TestVideo.combine([(shown, .video), (still, .video)], to: video) { i, track in
            track.isEnabled = i == 0
        }
        let asset = AVURLAsset(url: video)
        let composition = try await Exporter.makeComposition(asset: asset, copy: asset, ranges: cutsWithinAFrame,
                                                             placement: .unchanged)
        let output = AVURLAsset(url: folder.appendingPathComponent("cut.mov"))
        try await Exporter.export(asset: composition, timeRange: nil, to: output.url, fileType: .mov) { _ in }
        try #require(try await output.loadTracks(withMediaType: .video).count == 2)
        try await Exporter.checkForGaps(in: output, composition: composition, source: asset)
        #expect(try await Exporter.earlyFrame(in: output, composition: composition, source: asset) == nil)
    }

    /// The system keeps chapter images, but may leave out others.
    @Test func theVideoIsCheckedEvenIfADisabledTrackWasLeftOut() async throws {
        let still = try await TestVideo.makeStill()
        defer { try? FileManager.default.removeItem(at: still) }
        let asset = AVURLAsset(url: still)
        let composition = try await Exporter.makeComposition(asset: asset, copy: asset, ranges: cutsWithinAFrame,
                                                             placement: .unchanged)
        let output = folder.appendingPathComponent("one track.mov")
        try await Exporter.export(asset: composition, timeRange: nil, to: output, fileType: .mov) { _ in }

        let other = try #require(composition.addMutableTrack(withMediaType: .video,
                                                             preferredTrackID: kCMPersistentTrackID_Invalid))
        other.isEnabled = false
        try other.insertTimeRange(range(0, 1), of: try await asset.loadTracks(withMediaType: .video)[0], at: .zero)
        await #expect(throws: Exporter.UnexpectedGap.self) {
            try await Exporter.checkForGaps(in: AVURLAsset(url: output), composition: composition, source: asset)
        }
    }

    /// The file would be saved with sound only, or without a picture from some point on.
    /// If all video tracks are turned off, players show the first one.
    @Test(arguments: [true, false])
    func missingVideoIsNoticed(isEnabled: Bool) async throws {
        let video = try await TestVideo.makeWithSound(seconds: 3, compressed: true, in: folder)
        if !isEnabled {
            let movie = AVMutableMovie(url: video)
            try await movie.loadTracks(withMediaType: .video)[0].isEnabled = false
            try movie.writeHeader(to: video, fileType: .mov, options: .addMovieHeaderToDestination)
            let track = try await AVURLAsset(url: video).loadTracks(withMediaType: .video)[0]
            try #require(try await !track.load(.isEnabled))
        }
        let asset = AVURLAsset(url: video)
        let expected = try await Exporter.makeComposition(asset: asset, ranges: [range(0, 3)])
        func check(_ name: String, videoEnd: Double) async throws {
            let shorter = try await Exporter.makeComposition(asset: asset, ranges: [range(0, 3)])
            for track in shorter.tracks(withMediaType: .video) {
                if videoEnd == 0 {
                    shorter.removeTrack(track)
                } else {
                    track.removeTimeRange(range(videoEnd, 3))
                }
            }
            let output = folder.appendingPathComponent(name)
            try await Exporter.export(asset: shorter, timeRange: nil, to: output, fileType: .mov) { _ in }
            try await Exporter.checkForMissingVideo(in: AVURLAsset(url: output), composition: expected, source: asset)
        }
        try await check("whole.mov", videoEnd: 3)
        try await check("rounded.mov", videoEnd: 2.95)
        await #expect(throws: Exporter.UnexpectedGap.self) { try await check("short.mov", videoEnd: 2) }
        await #expect(throws: Exporter.UnexpectedGap.self) { try await check("sound.mov", videoEnd: 0) }
    }

    /// Only the track that isn't shown is in the file.
    @Test func aDisabledTrackDoesNotHideThatTheVideoIsMissing() async throws {
        let video = try await TestVideo.make()
        defer { try? FileManager.default.removeItem(at: video) }
        let asset = AVURLAsset(url: video)
        let track = try await asset.loadTracks(withMediaType: .video)[0]
        func addDisabledTrack(to composition: AVMutableComposition) throws {
            let other = try #require(composition.addMutableTrack(withMediaType: .video,
                                                                 preferredTrackID: kCMPersistentTrackID_Invalid))
            other.isEnabled = false
            try other.insertTimeRange(range(0, 2), of: track, at: .zero)
        }
        let disabledOnly = AVMutableComposition()
        try addDisabledTrack(to: disabledOnly)
        let output = folder.appendingPathComponent("disabled.mov")
        try await Exporter.export(asset: disabledOnly, timeRange: nil, to: output, fileType: .mov) { _ in }
        let exported = try await AVURLAsset(url: output).loadTracks(withMediaType: .video)
        try #require(exported.count == 1)

        let expected = try await Exporter.makeComposition(asset: asset, ranges: [range(0, 2)])
        try addDisabledTrack(to: expected)
        await #expect(throws: Exporter.UnexpectedGap.self) {
            try await Exporter.checkForMissingVideo(in: AVURLAsset(url: output), composition: expected, source: asset)
        }
    }

    /// Without the frame, the picture would be black until the next one.
    @Test(arguments: [AVFileType.mov, .mp4])
    func aCutWithinAFrameLeavesNoGap(fileType: AVFileType) async throws {
        let still = try await TestVideo.makeStill()
        defer { try? FileManager.default.removeItem(at: still) }
        let output = folder.appendingPathComponent("still.\(fileType == .mov ? "mov" : "mp4")")
        try await Exporter.exportMerged(asset: AVURLAsset(url: still), ranges: [range(0, 2), range(3, 5.3)],
                                        to: output, fileType: fileType) { _ in }
        let segments = try await AVURLAsset(url: output).loadTracks(withMediaType: .video)[0].load(.segments)
        #expect(segments.filter(\.isEmpty).isEmpty)
        for (time, original) in [(1.9, 1.9), (2.5, 3.5), (3.5, 4.5), (4, 5)] {
            try await expectSameFrame(in: output, at: time, as: still, at: original)
        }
    }

    /// The export also writes a frame after the still part if the still one builds on it. It must not
    /// appear before its time. The place of a frame among the reordered ones decides what it builds on.
    @Test(arguments: 17...20)
    func severalCutsWithinAFrameDoNotShowALaterOne(framesBeforeCuts: Int64) async throws {
        let still = try await TestVideo.makeStill(framesBeforeCut: framesBeforeCuts, codec: .hevc,
                                             keepsFrameOrder: false)
        defer { try? FileManager.default.removeItem(at: still) }
        let output = folder.appendingPathComponent("several.mov")
        try await Exporter.exportMerged(asset: AVURLAsset(url: still),
                                        ranges: cutsWithinAFrame,
                                        to: output, fileType: .mov) { _ in }
        for (time, original) in [(0.31, 0.31), (1, 1), (1.6, 1.9), (2.5, 2.9), (4, 4.4), (4.61, 5.01)] {
            try await expectSameFrame(in: output, at: time, as: still, at: original)
        }
        #expect(isApproximately(try await TestVideo.duration(of: output), 4.9, tolerance: 0.01))
    }

    /// The export is only made again if this finds something.
    @Test func aLaterFrameShownTooEarlyIsNoticed() async throws {
        var noticed: [Exporter.CutPlacement: Int] = [:]
        for framesBeforeCuts in Int64(17)...20 {
            let still = try await TestVideo.makeStill(framesBeforeCut: framesBeforeCuts, codec: .hevc,
                                                 keepsFrameOrder: false)
            defer { try? FileManager.default.removeItem(at: still) }
            let asset = AVURLAsset(url: still)
            for placement in [Exporter.CutPlacement.unchanged, .frameEnd] {
                let output = folder.appendingPathComponent("\(framesBeforeCuts) \(placement).mov")
                let composition = try await Exporter.makeComposition(
                    asset: asset, ranges: cutsWithinAFrame, placement: placement)
                _ = try await Exporter.export(asset: composition, timeRange: nil, to: output, fileType: .mov,
                                              progress: { _ in })
                if try await Exporter.earlyFrame(in: AVURLAsset(url: output), composition: composition,
                                                 source: asset) != nil {
                    noticed[placement, default: 0] += 1
                }
            }
        }
        // Which of the videos show it is up to the encoder.
        #expect(noticed[.unchanged, default: 0] > 0)
        #expect(noticed[.frameEnd] == nil)
    }

    /// Which videos the system makes this mistake with is up to the encoder, so this one is made to look like it.
    @Test func aLaterFrameRightAfterTheStartOfTheRightOneIsNoticed() async throws {
        // One frame is shown from 1 to 5 seconds.
        let video = try await TestVideo.makeStill(framesBeforeCut: 31)
        defer { try? FileManager.default.removeItem(at: video) }
        let asset = AVURLAsset(url: video)
        let composition = try await Exporter.makeComposition(asset: asset, ranges: [range(0, 0.5), range(1, 2.5)],
                                                             placement: .unchanged)

        // The same frame starts at 0.5 seconds here. Then another comes 10 ms later, or none.
        for later in [[306], []] as [[Int64]] {
            let output = try await TestVideo.make(seconds: 2, frameTimes: (0...15).map { $0 * 20 } + later,
                                                  keepsFrameOrder: true)
            defer { try? FileManager.default.removeItem(at: output) }
            let early = try await Exporter.earlyFrame(in: AVURLAsset(url: output), composition: composition,
                                                      source: asset)
            #expect((early != nil) == !later.isEmpty)
            if let early { #expect(isApproximately(early.seconds, 0.5, tolerance: 0.02)) }
        }
    }

    /// Which of the videos need another placement is up to the encoder. With `.unchanged` alone, some
    /// show a frame too early.
    @Test func onlyAnExportWithAnEarlyFrameIsMadeAgain() async throws {
        var early = 0
        for framesBeforeCuts in Int64(17)...20 {
            let still = try await TestVideo.makeStill(framesBeforeCut: framesBeforeCuts, codec: .hevc,
                                                 keepsFrameOrder: false)
            defer { try? FileManager.default.removeItem(at: still) }
            func export(_ placements: [Exporter.CutPlacement]) async throws -> (Exporter.MergedExport, count: Int) {
                let output = folder.appendingPathComponent("\(framesBeforeCuts) \(placements.count).mov")
                return try await exportCounting(AVURLAsset(url: still), to: output, placements: placements)
            }
            // The same again can't help.
            let (unchanged, count) = try await export([.unchanged, .unchanged])
            #expect(count == 1)
            let (moved, countWithOther) = try await export([.unchanged, .unchanged, .frameEnd])
            #expect(moved.earlyFrame == nil)
            #expect(countWithOther == (unchanged.earlyFrame == nil ? 1 : 2))
            guard let time = unchanged.earlyFrame else { continue }
            early += 1
            // In the last segment, which starts in the still part.
            #expect(time >= range(2.1, 3).start && time < range(4.5, 5).start, "\(time.seconds)")
        }
        #expect(early > 0)
    }

    /// The frames of a video with a changed speed are compared, but an early one is still better than no video.
    @Test func anEarlyFrameIsAcceptedInAVideoWithAChangedSpeed() async throws {
        let ranges = [range(0, 1.1), range(1.4, 2.4), range(2.5, 4.7)]
        var early = 0
        for framesBeforeCuts in Int64(17)...20 {
            let still = try await TestVideo.makeStill(framesBeforeCut: framesBeforeCuts, codec: .hevc,
                                                 keepsFrameOrder: false)
            defer { try? FileManager.default.removeItem(at: still) }
            var times: [CMTime?] = []
            for isSlowed in [false, true] {
                if isSlowed {
                    // After the ranges.
                    let movie = AVMutableMovie(url: still)
                    let track = try #require(try await movie.loadTracks(withMediaType: .video).first)
                    track.scaleTimeRange(range(4.8, 5.3), toDuration: CMTime(value: 1, timescale: 1))
                    try movie.writeHeader(to: still, fileType: .mov, options: .addMovieHeaderToDestination)
                }
                let output = folder.appendingPathComponent("\(framesBeforeCuts) \(isSlowed).mov")
                let merged = try await Exporter.exportMerged(asset: AVURLAsset(url: still), ranges: ranges, to: output,
                                                             fileType: .mov, placements: [.unchanged]) { _ in }
                times.append(merged.earlyFrame)
            }
            #expect(times[0] == times[1])
            if times[0] != nil { early += 1 }
        }
        #expect(early > 0)
    }

    /// Which videos the system makes these mistakes with is up to the encoder, so this only pretends to export.
    @Test func anEarlyFrameIsAcceptedIfNothingElseWorks() async throws {
        enum Outcome { case fine, early, gap, failed, diskFull, cancelled }
        func export(_ outcomes: [Outcome]) async throws -> (tried: [Int], hasEarlyFrame: Bool) {
            var tried: [Int] = []
            let merged = try await Exporter.exportFirstUsable(Array(outcomes.indices)) { i, acceptsEarlyFrame in
                tried.append(i)
                switch outcomes[i] {
                case .gap: throw Exporter.UnexpectedGap()
                case .failed: throw AVError(.unknown)
                case .diskFull: throw AVError(.diskFull)
                case .cancelled: throw CancellationError()
                case .early where !acceptsEarlyFrame: throw Exporter.FrameTooEarly()
                case .early, .fine:
                    return Exporter.MergedExport(url: self.folder, earlyFrame: outcomes[i] == .early ? .zero : nil)
                }
            }
            return (tried, merged.earlyFrame != nil)
        }
        for (outcomes, tried, hasEarlyFrame) in [
            ([.fine, .gap], [0], false),
            ([.early, .gap, .fine], [0, 1, 2], false),
            ([.gap, .early], [0, 1], true),
            ([.early, .early, .gap], [0, 1, 2, 0], true),
            ([.gap, .early, .gap], [0, 1, 2, 1], true),
            ([.early, .failed, .fine], [0, 1, 2], false),
            ([.early, .gap, .failed], [0, 1, 2, 0], true),
            ([.gap, .failed, .fine], [0, 1, 2], false),
            ([.gap, .failed, .early], [0, 1, 2], true),
        ] as [([Outcome], [Int], Bool)] {
            let result = try await export(outcomes)
            #expect(result.tried == tried, "\(outcomes)")
            #expect(result.hasEarlyFrame == hasEarlyFrame, "\(outcomes)")
        }
        await #expect(throws: ExportError.self) { _ = try await export([.gap, .gap]) }
        // Says more than that the export failed.
        await #expect(throws: AVError(.unknown)) { _ = try await export([.gap, .failed, .gap]) }
        await #expect(throws: AVError(.diskFull)) { _ = try await export([.gap, .diskFull, .fine]) }
        // Trying again wouldn't help.
        await #expect(throws: AVError(.unknown)) { _ = try await export([.failed, .fine]) }
        await #expect(throws: AVError(.diskFull)) { _ = try await export([.early, .diskFull, .fine]) }
        await #expect(throws: CancellationError.self) { _ = try await export([.early, .cancelled, .fine]) }
    }

    /// Rounding may shorten each segment a little, which adds up.
    @Test func manySegmentsDoNotLookLikeALaterFrame() async throws {
        let slow = try await TestVideo.make(seconds: 12, frameTimes: (0..<48).map { $0 * 150 }, codec: .hevc)
        defer { try? FileManager.default.removeItem(at: slow) }
        let asset = AVURLAsset(url: slow)
        // At times that the timescale of the file can't hold.
        let ranges = (0..<30).map { i in
            CMTimeRange(start: CMTime(value: Int64(i) * 36_000 + 7, timescale: 90_000),
                        duration: CMTime(value: 27_149, timescale: 90_000))
        }
        let output = folder.appendingPathComponent("many.mov")
        let composition = try await Exporter.makeComposition(asset: asset, ranges: ranges)
        _ = try await Exporter.export(asset: composition, timeRange: nil, to: output, fileType: .mov,
                                      progress: { _ in })
        #expect(try await Exporter.earlyFrame(in: AVURLAsset(url: output), composition: composition,
                                              source: asset) == nil)
    }

    /// There are frames from 0 to 1, 1 to 5 and 5 to 6 seconds.
    @Test func cutsWithinAFrameAreMovedToItsEnd() {
        func moved(_ ranges: [(Double, Double)],
                   placement: Exporter.CutPlacement = .frameEnd) -> [Exporter.Piece] {
            var start = CMTime.zero
            let pieces = ranges.map { from, to in
                defer { start = start + range(from, to).duration }
                return Exporter.Piece(source: range(from, to), start: start)
            }
            return Exporter.movingCutsWithinFrames(pieces, placement: placement) { time in
                time < range(0, 1).end ? range(0, 1) : time < range(0, 5).end ? range(1, 5) : range(5, 6)
            }
        }
        func piece(_ from: Double, _ to: Double, at start: Double) -> Exporter.Piece {
            Exporter.Piece(source: range(from, to), start: range(start, start).start)
        }
        // The frame goes on for the second that both sides show, and the next one follows.
        #expect(moved([(0, 1.5), (4.5, 6)]) == [piece(0, 2, at: 0), piece(5, 6, at: 2)])
        // Several cuts in the same frame.
        #expect(moved([(0, 1.5), (2, 2.5), (3, 3.5), (4.5, 6)]) == [piece(0, 3, at: 0), piece(5, 6, at: 3)])
        // Only a part of the frame. It ends with the frame.
        #expect(moved([(2, 3)]) == [piece(4, 5, at: 0)])
        #expect(moved([(2, 3)], placement: .joined) == [piece(2, 3, at: 0)])
        #expect(moved([(0, 1.5), (4.5, 6)], placement: .unchanged).map(\.source) == [range(0, 1.5), range(4.5, 6)])
        // The frame starts only after the cut.
        #expect(moved([(0, 1), (3, 6)]) == [piece(0, 3, at: 0), piece(5, 6, at: 3)])
        // Cuts between frames and overlaps stay.
        for ranges: [(Double, Double)] in [[(0, 1), (5, 6)], [(0, 2), (1.5, 6)]] {
            #expect(moved(ranges).map(\.source) == ranges.map { range($0.0, $0.1) })
        }
    }

    /// The frames on both sides build on the same others, which are stored in another order.
    @Test func cutsOfAFewReorderedFramesLeaveNoGaps() async throws {
        let video = try await TestVideo.make(seconds: 2, keyframeInterval: 12,
                                             frameTimes: (0..<60).map { Int64($0) * 20 }, codec: .hevc)
        defer { try? FileManager.default.removeItem(at: video) }
        func time(_ frame: Double) -> Double { frame / 30 }
        for end in stride(from: 13.0, to: 21, by: 1) {
            let start = end + 1 + end.truncatingRemainder(dividingBy: 3)
            let output = folder.appendingPathComponent("reordered-\(end).mov")
            let ranges = [range(time(2), time(end)), range(time(start), time(start + 15))]
            try await Exporter.exportMerged(asset: AVURLAsset(url: video), ranges: ranges,
                                            to: output, fileType: .mov) { _ in }
            let track = try await AVURLAsset(url: output).loadTracks(withMediaType: .video)[0]
            #expect(try await track.load(.segments).filter(\.isEmpty).isEmpty, "\(end)–\(start)")
            for frame in [0.5, 1.5, 2.5] {
                try await expectSameFrame(in: output, at: time(end - 2 + frame), as: video, at: time(start + frame))
            }
        }
    }

    /// Exports both ranges from the same asset, which leaves the gap.
    @Test func aGapThatShouldNotBeThereIsNoticed() async throws {
        let still = try await TestVideo.makeStill()
        defer { try? FileManager.default.removeItem(at: still) }
        let asset = AVURLAsset(url: still)
        let track = try await asset.loadTracks(withMediaType: .video)[0]
        let composition = AVMutableComposition()
        let target = try #require(composition.addMutableTrack(withMediaType: .video,
                                                              preferredTrackID: kCMPersistentTrackID_Invalid))
        try target.insertTimeRange(range(0, 2), of: track, at: .zero)
        try target.insertTimeRange(range(3, 5.3), of: track, at: CMTime(value: 2, timescale: 1))
        let output = folder.appendingPathComponent("gap.mov")
        try await Exporter.export(asset: composition, timeRange: nil, to: output, fileType: .mov) { _ in }
        await #expect(throws: Exporter.UnexpectedGap.self) {
            try await Exporter.checkForGaps(in: AVURLAsset(url: output), composition: composition, source: asset)
        }
    }

    /// The end without a picture is no reason to accept a gap before it.
    @Test func aGapIsNoticedEvenIfTheSoundIsLonger() async throws {
        let still = try await TestVideo.makeStill()
        defer { try? FileManager.default.removeItem(at: still) }
        let silence = folder.appendingPathComponent("silence.caf")
        try TestVideo.writeSilence(seconds: 12, to: silence)
        let video = folder.appendingPathComponent("long sound.mov")
        try await TestVideo.combine([(still, .video), (silence, .audio)], to: video) { _, _ in }
        let asset = AVURLAsset(url: video)
        let ranges = [range(0, 2), range(3, 12)]

        await #expect(throws: ExportError.self) {
            try await Exporter.exportMerged(asset: asset, copy: asset, ranges: ranges,
                                            to: self.folder.appendingPathComponent("gap.mov"), fileType: .mov,
                                            placements: [.unchanged]) { _ in }
        }
        let output = folder.appendingPathComponent("merged.mov")
        try await Exporter.exportMerged(asset: asset, ranges: ranges, to: output, fileType: .mov) { _ in }
        #expect(isApproximately(try await TestVideo.duration(of: output), 11, tolerance: 0.1))
    }

    /// 10 s, of which this part is changed to last 5 s.
    private func makeWithChangedSpeed(_ part: CMTimeRange) async throws -> AVURLAsset {
        try await makeWithChangedSpeed { $0.scaleTimeRange(part, toDuration: CMTime(value: 5, timescale: 1)) }
    }

    private func makeWithChangedSpeed(_ change: (AVMutableMovieTrack) -> Void) async throws -> AVURLAsset {
        let made = try await TestVideo.make(seconds: 10, frameTimes: (0..<300).map { $0 * 20 }, keepsFrameOrder: true)
        let video = folder.appendingPathComponent("source.mov")
        try FileManager.default.moveItem(at: made, to: video)
        let movie = AVMutableMovie(url: video)
        let track = try #require(try await movie.loadTracks(withMediaType: .video).first)
        // Fine enough for short steps.
        movie.timescale = 24000
        change(track)
        try movie.writeHeader(to: video, fileType: .mov, options: .addMovieHeaderToDestination)
        return AVURLAsset(url: video, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
    }

    private func expectFrames(in output: URL, of composition: AVComposition, from source: AVAsset, toBeRight isRight: Bool,
                              acceptsEarlyFrames: Bool = false,
                              sourceLocation: SourceLocation = #_sourceLocation) async throws {
        func check() async throws {
            try await Exporter.checkFrames(in: AVURLAsset(url: output), composition: composition, source: source,
                                           acceptsEarlyFrames: acceptsEarlyFrames)
        }
        if isRight {
            try await check()
        } else {
            await #expect(throws: Exporter.WrongFrames.self, "\(output.lastPathComponent)",
                          sourceLocation: sourceLocation) { try await check() }
        }
    }

    /// The middle of the frame is right in all of these.
    @Test func aFrameThatIsOnlyWrongNearItsStartOrEndIsNoticed() async throws {
        // One frame is shown from 0.6 to 4.6 s.
        let still = try await TestVideo.makeStill()
        defer { try? FileManager.default.removeItem(at: still) }
        let asset = AVURLAsset(url: still)
        let expected = try await Exporter.makeComposition(asset: asset, ranges: [range(1, 3)])
        for (name, ranges, isRight) in [
            ("right", [range(1, 3)], true),
            ("start", [range(0, 0.03), range(1.03, 3)], false),
            ("end", [range(1, 2.9), range(0, 0.1)], false),
        ] {
            let composition = try await Exporter.makeComposition(asset: asset, ranges: ranges, placement: .unchanged)
            let output = folder.appendingPathComponent("\(name).mov")
            try await Exporter.export(asset: composition, timeRange: nil, to: output, fileType: .mov) { _ in }
            try await expectFrames(in: output, of: expected, from: asset, toBeRight: isRight)
        }
    }

    /// As in uncompressed and DV videos. The wrong frames are as large and as long as the right ones.
    @Test func wrongFramesOfTheSameSizeAreNoticed() async throws {
        let video = folder.appendingPathComponent("uncompressed.mov")
        try await TestVideo.write(TestVideo.uncompressedSamples(count: 60), to: video)
        let asset = AVURLAsset(url: video)
        let lastFrame = range(59.0 / 30, 2)
        for (name, wanted, ranges, isRight) in [
            ("right", range(0, 2), [range(0, 2)], true),
            ("wrong", range(0, 2), [range(0, 1), range(0.5, 1.5)], false),
            // There's no other in the same part to compare its size with.
            ("last right", lastFrame, [lastFrame], true),
            ("last wrong", lastFrame, [range(1, 31.0 / 30)], false),
        ] {
            let expected = try await Exporter.makeComposition(asset: asset, ranges: [wanted])
            let composition = try await Exporter.makeComposition(asset: asset, ranges: ranges)
            let output = folder.appendingPathComponent("\(name).mov")
            try await Exporter.export(asset: composition, timeRange: nil, to: output, fileType: .mov) { _ in }
            try await expectFrames(in: output, of: expected, from: asset, toBeRight: isRight)
        }
    }

    /// Such a frame isn't worth a warning, so it mustn't look like a wrong one either.
    @Test func anEarlyFrameThatCutsAShortOneShorterIsAccepted() async throws {
        // Each frame is shown for 60 ms. The one at 2.7 s is a keyframe, whose size differs.
        let video = try await TestVideo.make(seconds: 4, frameTimes: (0..<66).map { $0 * 36 }, keepsFrameOrder: true)
        defer { try? FileManager.default.removeItem(at: video) }
        let asset = AVURLAsset(url: video)
        let expected = try await Exporter.makeComposition(asset: asset, ranges: [range(0, 1.2), range(2.4, 3.6)],
                                                          placement: .unchanged)
        // The keyframe comes 30 ms too early.
        let early = try await Exporter.makeComposition(
            asset: asset, ranges: [range(0, 1.2), range(2.4, 2.67), range(2.7, 2.73), range(2.7, 3.6)],
            placement: .unchanged)
        let output = folder.appendingPathComponent("early.mov")
        try await Exporter.export(asset: early, timeRange: nil, to: output, fileType: .mov) { _ in }
        func check(acceptsEarlyFrames: Bool) async throws {
            try await Exporter.checkFrames(in: AVURLAsset(url: output), composition: expected, source: asset,
                                           acceptsEarlyFrames: acceptsEarlyFrames)
        }
        try await check(acceptsEarlyFrames: true)
        await #expect(throws: Exporter.WrongFrames.self) { try await check(acceptsEarlyFrames: false) }
    }

    /// As in most videos.
    @Test(arguments: [(count: 1, kept: 0.25, isRight: true), (6, 0.25, false), (8, 0.6, true)])
    func anEarlyFrameThatCutsAVeryShortOneShorterIsAccepted(count: Int, kept: Double, isRight: Bool) async throws {
        // The size of a keyframe differs from that of the one before, which the single frame is. Or all are keyframes.
        let (interval, first) = count == 1 ? (15, 74.0) : (1, 60.0)
        let video = try await TestVideo.make(seconds: 4, keyframeInterval: interval, keepsFrameOrder: true)
        defer { try? FileManager.default.removeItem(at: video) }
        let asset = AVURLAsset(url: video)
        func frames(_ start: Double, _ end: Double) -> CMTimeRange { range(start / 30, end / 30) }
        let expected = try await Exporter.makeComposition(
            asset: asset, ranges: [range(0, 1), frames(first - 2, 90)], placement: .unchanged)
        // The next frame already comes after this part of each.
        let end = first + Double(count)
        let early = try await Exporter.makeComposition(
            asset: asset, ranges: [range(0, 1), frames(first - 2, first + kept), frames(first + 1, end + 1 - kept), frames(end, 90)],
            placement: .unchanged)
        let output = folder.appendingPathComponent("early.mov")
        try await Exporter.export(asset: early, timeRange: nil, to: output, fileType: .mov) { _ in }
        try await expectFrames(in: output, of: expected, from: asset, toBeRight: isRight, acceptsEarlyFrames: true)
        // Only the middle counts here.
        try await expectFrames(in: output, of: expected, from: asset, toBeRight: kept > 0.5)
    }

    /// One is hard to notice, but not many in a row.
    @Test func manyShortFramesInARowMustNotBeEarly() async throws {
        // Each frame is shown for 60 ms, and is a keyframe.
        let video = try await TestVideo.make(seconds: 4, keyframeInterval: 1, frameTimes: (0..<66).map { $0 * 36 },
                                             keepsFrameOrder: true)
        defer { try? FileManager.default.removeItem(at: video) }
        let asset = AVURLAsset(url: video)
        let expected = try await Exporter.makeComposition(asset: asset, ranges: [range(0, 1.2), range(2.4, 3.6)],
                                                          placement: .unchanged)
        for (count, isRight) in [(2, true), (6, false)] {
            // This many frames after the cut come 30 ms too early.
            let end = 2.4 + Double(count) * 0.06
            let early = try await Exporter.makeComposition(
                asset: asset, ranges: [range(0, 1.2), range(2.4, 2.43), range(2.46, end + 0.03), range(end, 3.6)],
                placement: .unchanged)
            let output = folder.appendingPathComponent("\(count).mov")
            try await Exporter.export(asset: early, timeRange: nil, to: output, fileType: .mov) { _ in }
            try await expectFrames(in: output, of: expected, from: asset, toBeRight: isRight, acceptsEarlyFrames: true)
        }
    }

    /// The check for gaps ignores these too.
    @Test func aVideoThatEndsALittleEarlyHasNoWrongFrames() async throws {
        // One frame is shown from 0.6 to 4.6 s.
        let still = try await TestVideo.makeStill()
        defer { try? FileManager.default.removeItem(at: still) }
        let asset = AVURLAsset(url: still)
        let expected = try await Exporter.makeComposition(asset: asset, ranges: [range(1, 3)])
        for (end, isRight) in [(2.95, true), (2.7, false)] {
            let shorter = try await Exporter.makeComposition(asset: asset, ranges: [range(1, end)])
            let output = folder.appendingPathComponent("\(end).mov")
            try await Exporter.export(asset: shorter, timeRange: nil, to: output, fileType: .mov) { _ in }
            try await expectFrames(in: output, of: expected, from: asset, toBeRight: isRight)
        }
    }

    /// Rounding adds up over the segments, also if the export split or joined some.
    @Test func partsAreFoundInAnExportWithOtherSegments() throws {
        func segments(_ starts: [Double], end: Double) -> [AVCompositionTrackSegment] {
            zip(starts, starts.dropFirst() + [end]).map { start, end in
                let time = CMTimeRange(start: CMTime(seconds: start, preferredTimescale: 1000),
                                       end: CMTime(seconds: end, preferredTimescale: 1000))
                // In another order in the source, or the composition would join them.
                let source = CMTimeRange(start: CMTime(value: 10, timescale: 1) - time.start, duration: time.duration)
                return AVCompositionTrackSegment(url: folder, trackID: 1, sourceTimeRange: source,
                                                 targetTimeRange: time)
            }
        }
        let composition = AVMutableComposition()
        let track = try #require(composition.addMutableTrack(withMediaType: .video, preferredTrackID: 1))
        track.segments = segments([0, 1, 2, 3], end: 4)
        func starts(_ exported: [Double]) -> [Double] {
            Exporter.partsAsExported(of: track, in: segments(exported, end: 4)).map(\.target.start.seconds)
        }
        #expect(starts([0, 0.999, 1.998, 2.997]) == [0, 0.999, 1.998, 2.997])
        #expect(starts([0, 0.999, 1.5, 1.998, 2.997]) == [0, 0.999, 1.998, 2.997])
        #expect(starts([0, 0.999, 2.997]) == [0, 0.999, 1.999, 2.997])
        // That's more than rounding.
        #expect(starts([0, 0.9, 1.998, 2.997]) == [0, 1, 1.998, 2.997])
    }

    /// The system saves such exports with wrong or missing frames, and reports no error.
    @Test func wrongFramesAtAChangedSpeedAreNotSaved() async throws {
        // Slower from 3 to 8 s.
        let asset = try await makeWithChangedSpeed(range(3, 5))
        let output = folder.appendingPathComponent("speed.mov")
        do {
            try await Exporter.exportMerged(asset: asset, ranges: [range(0.5, 1.5), range(5, 7)], to: output,
                                            fileType: .mov) { _ in }
            Issue.record("Saved")
        } catch ExportError.changedSpeed {
            #expect(Exporter.mayOnlyAffectOneRange(ExportError.changedSpeed))
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path) == ["source.mov"])

        // The parts at the original speed can still be exported.
        try await Exporter.exportMerged(asset: asset, ranges: [range(0.5, 1.5), range(9, 10)], to: output,
                                        fileType: .mov) { _ in }
        try await expectSameFrame(in: output, at: 0.51, as: asset.url, at: 1.01)
        try await expectSameFrame(in: output, at: 1.51, as: asset.url, at: 9.51)
    }

    /// Each step of a gradual change adds too little time to be noticed by itself.
    @Test(arguments: [false, true], [(60, 14), (240, 12)])
    func wrongFramesInShortStepsAreNotSaved(merged: Bool, steps: (perSecond: Int64, tenths: Int64)) async throws {
        // 2 s are slower, from 3 s.
        let asset = try await makeWithChangedSpeed {
            TestVideo.slowDownInShortSteps($0, from: 3, count: 2 * steps.perSecond,
                                           perSecond: steps.perSecond, tenths: steps.tenths)
        }
        await #expect {
            try await self.export(asset, range(0.5, 6), merged: merged, to: "speed.mov")
        } throws: { error in
            if case ExportError.changedSpeed = error { true } else { false }
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path) == ["source.mov"])

        // The part before can still be exported.
        let output = try await export(asset, range(1, 2.5), merged: merged, to: "speed.mov")
        try await expectSameFrame(in: output, at: merged ? 0.81 : 0.51, as: asset.url, at: 1.51)
    }

    /// Without a composition, the system exports wrong frames of this one.
    @Test func aRangeAtAChangedSpeedIsExportedInAnotherWay() async throws {
        let asset = try await makeWithChangedSpeed(range(0, 10))
        let output = folder.appendingPathComponent("speed.mov")
        let progress = ProgressRecorder()
        try await Exporter.export(asset: asset, timeRange: range(2, 3), to: output, fileType: .mov) { progress.record($0) }
        for time in [0.01, 0.51, 0.91] {
            try await expectSameFrame(in: output, at: time, as: asset.url, at: 2 + time)
        }
        #expect(isApproximately(try await TestVideo.duration(of: output), 1, tolerance: 0.05))
        #expect(progress.all == progress.all.sorted(), "\(progress.all)")
        #expect(progress.last == 1)
    }

    @Test func mergedExportKeepsEveryTrackAndTheMetadata() async throws {
        let rich = try await TestVideo.make(seconds: 2)
        defer { try? FileManager.default.removeItem(at: rich) }
        let date = "2020-01-02T03:04:05+0900"
        try await TestVideo.addExtras(to: rich, creationDate: date)

        let asset = AVURLAsset(url: rich)
        let output = folder.appendingPathComponent("rich.mov")
        try await Exporter.exportMerged(asset: asset, ranges: [range(0, 0.5), range(1, 1.5)],
                                        to: output, fileType: .mov) { _ in }

        let merged = AVURLAsset(url: output)
        let videos = try await merged.loadTracks(withMediaType: .video)
        try #require(videos.count == 2)
        #expect(try await videos[0].load(.isEnabled))
        #expect(try await !videos[1].load(.isEnabled))
        #expect(try await videos[1].load(.languageCode) == "jpn")

        let dates = AVMetadataItem.metadataItems(from: try await merged.load(.metadata),
                                                 filteredByIdentifier: .quickTimeMetadataCreationDate)
        #expect(try await dates.first?.load(.stringValue) == date)
    }

    private func chapterList(_ identifier: String, _ chapters: [ChapterList.Chapter]) -> AVMetadataItem {
        let item = AVMutableMetadataItem()
        item.identifier = AVMetadataIdentifier(identifier)
        item.dataType = kCMMetadataBaseDataType_RawData as String
        item.value = ChapterList(chapters: chapters).data as NSData
        return item
    }

    private func chapters(of asset: AVAsset) async throws -> [ChapterList.Chapter]? {
        let items = try await asset.load(.metadata).filter { $0.identifier?.rawValue.hasSuffix("/chpl") == true }
        #expect(items.count < 2)
        return try await items.first?.load(.dataValue).flatMap(ChapterList.init)?.chapters
    }

    /// The system doesn't copy it to the other kind of file.
    @Test(arguments: [(AVFileType.mov, "mov"), (.mp4, "mp4"), (.m4v, "m4v")])
    func theChapterListOfAQuickTimeFileIsKept(type: (AVFileType, String)) async throws {
        let list = chapterList("udta/chpl", [chapter("One", 0), chapter("Two", 1.2)])
        let video = try await Exporter.export(asset: AVURLAsset(url: source), timeRange: nil, metadata: [list],
                                              to: FollowedItem(folder), name: "chapters.mov", fileType: .mov) { _ in }
        let asset = AVURLAsset(url: video)
        try #require(try await chapters(of: asset)?.count == 2)
        let output = folder.appendingPathComponent("exported.\(type.1)")
        try await Exporter.export(asset: asset, timeRange: range(0.5, 1.5), to: output, fileType: type.0) { _ in }
        #expect(try await chapters(of: AVURLAsset(url: output)) == [chapter("One", 0), chapter("Two", 0.7)])
    }

    /// FFmpeg also writes the chapters as a list, with the times of the whole video. Other players would show
    /// them in the wrong places of an export. Some cameras only write the date in the header of the file.
    @Test(arguments: [(AVFileType.mov, "mov"), (.mp4, "mp4"), (.m4v, "m4v")], [true, false])
    func exportsAdaptTheChapterListAndKeepTheDate(type: (AVFileType, String), merged: Bool) async throws {
        let list = chapterList("uiso/chpl", [chapter("One", 0), chapter("Two", 1.2)])
        let title = TestVideo.metadataItem(AVMetadataIdentifier("uiso/titl"), "Title")
        let video = try await Exporter.export(asset: AVURLAsset(url: source), timeRange: nil, metadata: [list, title],
                                              to: FollowedItem(folder), name: "chapters.mp4", fileType: .mp4) { _ in }
        let date = Date(timeIntervalSince1970: 1_577_934_245)
        try TestVideo.setHeaderDate(of: video, to: date)
        let asset = AVURLAsset(url: video)
        try #require(try await chapters(of: asset)?.count == 2)
        try #require(try await asset.load(.metadata).allSatisfy { $0.commonKey != .commonKeyCreationDate })
        try #require(try await asset.load(.creationDate)?.load(.dateValue) == date)

        let output = folder.appendingPathComponent("exported.\(type.1)")
        if merged {
            try await Exporter.exportMerged(asset: asset, ranges: [range(0, 0.5), range(1, 1.5)], to: output,
                                            fileType: type.0) { _ in }
        } else {
            try await Exporter.export(asset: asset, timeRange: range(0.5, 1.5), to: output, fileType: type.0) { _ in }
        }
        let exported = AVURLAsset(url: output)
        #expect(try await chapters(of: exported) == [chapter("One", 0), chapter("Two", 0.7)])
        #expect(try await exported.load(.creationDate)?.load(.dateValue) == date)
        let titles = try await exported.load(.commonMetadata).filter { $0.commonKey == .commonKeyTitle }
        #expect(try await titles.first?.load(.stringValue) == "Title")
    }

    /// M4V files have it in another place. The date in their header is that of the export.
    @Test func theDateOfAnM4VFileIsNotTakenFromItsHeader() async throws {
        let rich = try await TestVideo.make(seconds: 2)
        defer { try? FileManager.default.removeItem(at: rich) }
        try await TestVideo.addExtras(to: rich, creationDate: "2020-01-02T03:04:05+0900")
        let first = folder.appendingPathComponent("first.m4v"), second = folder.appendingPathComponent("second.mov")
        try await Exporter.export(asset: AVURLAsset(url: rich), timeRange: range(0, 1.5), to: first, fileType: .m4v) { _ in }
        try await Exporter.export(asset: AVURLAsset(url: first), timeRange: range(0, 1), to: second, fileType: .mov) { _ in }
        for file in [first, second] {
            let metadata = try await AVURLAsset(url: file).load(.metadata)
            #expect(metadata.filter { $0.identifier == .iTunesMetadataReleaseDate }.count == 1)
            // Elsewhere, the system would take the time of the export for the date otherwise.
            let dates = metadata.filter { $0.commonKey == .commonKeyCreationDate }
            #expect(dates.count == (file == first ? 0 : 1))
        }
        let date = try await AVURLAsset(url: second).load(.creationDate)?.load(.dateValue)
        #expect(date == ISO8601DateFormatter().date(from: "2020-01-02T03:04:05+09:00"))
    }

    /// The system can't read a month, and takes a year for a time of today.
    @Test(arguments: ["2010-05", "2010"])
    func anIncompleteDateStaysAsItIs(incomplete: String) async throws {
        let video = try await TestVideo.make(seconds: 2)
        defer { try? FileManager.default.removeItem(at: video) }
        try await TestVideo.addExtras(to: video, creationDate: incomplete)
        let output = folder.appendingPathComponent("incomplete.mov")
        try await Exporter.export(asset: AVURLAsset(url: video), timeRange: range(0.5, 1.5), to: output,
                                  fileType: .mov) { _ in }
        let dates = try await AVURLAsset(url: output).load(.metadata).filter { $0.commonKey == .commonKeyCreationDate }
        #expect(dates.count == 1)
        #expect(try await dates.first?.load(.stringValue) == incomplete)
    }

    /// The system ignores these, so the one in the header has to do.
    @Test(arguments: ["20200503", "2020/05/03", "2020-05", "2020"])
    func theHeaderDateIsKeptDespiteATagInAnotherForm(tag: String) async throws {
        let made = try await TestVideo.make(seconds: 2)
        defer { try? FileManager.default.removeItem(at: made) }
        let video = try await Exporter.export(asset: AVURLAsset(url: made), timeRange: nil,
                                              metadata: [TestVideo.metadataItem(.iTunesMetadataReleaseDate, tag)],
                                              to: FollowedItem(folder), name: "tagged.mp4", fileType: .mp4) { _ in }
        let date = Date(timeIntervalSince1970: 1_546_398_245)
        try TestVideo.setHeaderDate(of: video, to: date)
        let asset = AVURLAsset(url: video)
        try #require(try await asset.load(.metadata).contains { $0.identifier == .iTunesMetadataReleaseDate })
        for fileType in [AVFileType.mov, .mp4] {
            let output = folder.appendingPathComponent("dated.\(fileType == .mov ? "mov" : "mp4")")
            try await Exporter.export(asset: asset, timeRange: range(0.5, 1.5), to: output, fileType: fileType) { _ in }
            let exported = try await AVURLAsset(url: output).load(.creationDate)?.load(.dateValue)
            #expect(exported == date, "\(fileType.rawValue)")
        }
    }

    /// The date in the header of an M4V file is that of the export.
    @Test(arguments: [("m4v", AVFileType.mov), ("mp4", .m4v)])
    func aReleaseDateInAnotherFormStaysTheOnlyDateOfAnM4VFile(source: String, fileType: AVFileType) async throws {
        let made = try await TestVideo.make(seconds: 2)
        defer { try? FileManager.default.removeItem(at: made) }
        let video = try await Exporter.export(asset: AVURLAsset(url: made), timeRange: nil,
                                              metadata: [TestVideo.metadataItem(.iTunesMetadataReleaseDate, "2010-05")],
                                              to: FollowedItem(folder), name: "tagged.\(source)",
                                              fileType: source == "m4v" ? .m4v : .mp4) { _ in }
        let output = folder.appendingPathComponent("output.\(fileType == .m4v ? "m4v" : "mov")")
        try await Exporter.export(asset: AVURLAsset(url: video), timeRange: range(0.5, 1.5), to: output, fileType: fileType) { _ in }
        let metadata = try await AVURLAsset(url: output).load(.metadata)
        let dates = metadata.filter { $0.identifier == .iTunesMetadataReleaseDate }
        #expect(dates.count == 1)
        #expect(try await dates.first?.load(.stringValue) == "2010-05")
        #expect(!metadata.contains { $0.commonKey == .commonKeyCreationDate })
    }

    /// A year after it doesn't replace the date.
    @Test func theCompleteOneOfSeveralReleaseDatesIsKept() async throws {
        let made = try await TestVideo.make(seconds: 2)
        defer { try? FileManager.default.removeItem(at: made) }
        let video = try await Exporter.export(
            asset: AVURLAsset(url: made), timeRange: nil,
            metadata: ["2020-05-03", "2020"].map { TestVideo.metadataItem(.iTunesMetadataReleaseDate, $0) },
            to: FollowedItem(folder), name: "tagged.mp4", fileType: .mp4) { _ in }
        let asset = AVURLAsset(url: video)
        try #require(try await asset.load(.metadata).filter { $0.identifier == .iTunesMetadataReleaseDate }.count == 2)
        let output = folder.appendingPathComponent("output.mov")
        try await Exporter.export(asset: asset, timeRange: range(0.5, 1.5), to: output, fileType: .mov) { _ in }
        let dates = try await AVURLAsset(url: output).load(.metadata).filter { $0.commonKey == .commonKeyCreationDate }
        #expect(dates.count == 1)
        #expect(try await dates.first?.load(.stringValue)?.hasPrefix("2020-05-03") == true)
    }

    /// Only one date, with its time zone, although the header has one as well.
    @Test func singleExportsKeepTheirOwnDate() async throws {
        let rich = try await TestVideo.make(seconds: 2)
        defer { try? FileManager.default.removeItem(at: rich) }
        let date = "2020-01-02T03:04:05+0900"
        try await TestVideo.addExtras(to: rich, creationDate: date)
        let output = folder.appendingPathComponent("date.mov")
        try await Exporter.export(asset: AVURLAsset(url: rich), timeRange: range(0.5, 1.5), to: output,
                                  fileType: .mov) { _ in }
        let dates = try await AVURLAsset(url: output).load(.metadata).filter { $0.commonKey == .commonKeyCreationDate }
        #expect(dates.count == 1)
        #expect(try await dates.first?.load(.stringValue) == date)
    }

    @Test func mergedExportKeepsTheAudioVolume() async throws {
        let audio = folder.appendingPathComponent("audio.wav")
        try TestVideo.writeSilence(to: audio)
        let quiet = folder.appendingPathComponent("quiet.mov")
        try await TestVideo.combine([(source, .video), (audio, .audio)], to: quiet) { i, track in
            if i == 1 { track.preferredVolume = 0.25 }
        }

        let output = folder.appendingPathComponent("quiet-merged.mov")
        try await Exporter.exportMerged(asset: AVURLAsset(url: quiet), ranges: [range(0, 0.3), range(0.5, 0.8)],
                                        to: output, fileType: .mov) { _ in }
        for url in [quiet, output] {
            let track = try #require(try await AVURLAsset(url: url).loadTracks(withMediaType: .audio).first)
            #expect(try await track.load(.preferredVolume) == 0.25)
        }
    }

    /// Exports `last`, after another range if `merged`.
    @discardableResult
    private func export(_ asset: AVAsset, _ last: CMTimeRange, merged: Bool,
                        to name: String, suffix: String = "", _ type: AVFileType = .mov,
                        source: URL? = nil) async throws -> URL {
        let output = folder.appendingPathComponent(name)
        return merged
            ? try await Exporter.exportMerged(asset: asset, source: source, ranges: [range(0, 0.3), last],
                                              to: output, suffix: suffix, fileType: type) { _ in }.url
            : try await Exporter.export(asset: asset, source: source, timeRange: last,
                                        to: output, suffix: suffix, fileType: type) { _ in }
    }

    @Test(arguments: [false, true])
    func proResInMP4IsReportedAsUnsupported(merged: Bool) async throws {
        let proRes = try await TestVideo.make(seconds: 1, codec: .proRes422)
        defer { try? FileManager.default.removeItem(at: proRes) }
        let asset = AVURLAsset(url: proRes)
        do {
            try await export(asset, range(0.5, 0.8), merged: merged, to: "prores.mp4", .mp4)
            Issue.record("ProRes was written to MP4")
        } catch ExportError.unsupportedFileType(let type) {
            #expect(type == .mp4)
        }
        try await export(asset, range(0.5, 0.8), merged: merged, to: "prores.mov")
    }

    @Test(arguments: [false, true])
    func missingFramesAreReported(merged: Bool) async throws {
        let video = try await TestVideo.exportWithHeaderFirst(AVURLAsset(url: source), in: folder)
        try TestVideo.keepFrames(0.6, of: video)
        let asset = AVURLAsset(url: video)
        for (name, last) in [("across.mov", range(0.5, 2)), ("beyond.mov", range(1.6, 1.9))] {
            do {
                try await export(asset, last, merged: merged, to: name)
                Issue.record("\(name) was exported without all its frames")
            } catch ExportError.incompleteVideo {}
            #expect(!FileManager.default.fileExists(atPath: folder.appendingPathComponent(name).path))
        }
        // The message says that the rest can still be exported.
        let output = try await export(asset, range(0.5, 0.8), merged: merged, to: "rest.mov")
        #expect(isApproximately(try await TestVideo.duration(of: output), merged ? 0.6 : 0.3, tolerance: 0.05))
    }

    /// MP4 files leave these out, so there's a way to export the video.
    @Test(arguments: [(track: 1, type: AVFileType.mov), (2, .mov), (2, .m4v)], [false, true])
    func missingTimecodeOrChaptersSuggestMP4(missing: (track: Int, type: AVFileType), merged: Bool) async throws {
        let original = try await TestVideo.make(seconds: 4, withTimecode: true, withChapters: true)
        defer { try? FileManager.default.removeItem(at: original) }
        let video = try await TestVideo.exportWithHeaderFirst(AVURLAsset(url: original), as: .mov, in: folder)
        try TestVideo.moveFramesPastTheEnd(of: video, track: missing.track) { _ in 0 }
        try TestVideo.moveFramesPastTheEnd(of: video) { $0 - 1 }
        let asset = AVURLAsset(url: video)

        // Without a gap to the range it's merged with, which would leave out the timecode.
        do {
            try await export(asset, range(0.3, 1), merged: merged, to: "incomplete", missing.type)
            Issue.record("Exported without the timecode or chapters")
        } catch ExportError.incompleteTimecodeOrChapters {}
        try await export(asset, range(0.3, 1), merged: merged, to: "complete.mp4", .mp4)

        // Frames are missing there, too.
        do {
            try await export(asset, range(0.3, 4), merged: merged, to: "incomplete", missing.type)
            Issue.record("Exported without all frames")
        } catch ExportError.incompleteVideo {}
    }

    /// The asset still has the old place of the file then.
    @Test(arguments: [false, true])
    func missingTimecodeSuggestsMP4AfterTheDiskIsRenamed(merged: Bool) async throws {
        let original = try await TestVideo.make(seconds: 2, withTimecode: true)
        defer { try? FileManager.default.removeItem(at: original) }
        let video = try await TestVideo.exportWithHeaderFirst(AVURLAsset(url: original), as: .mov, in: folder)
        try TestVideo.moveFramesPastTheEnd(of: video, track: 1) { _ in 0 }
        let asset = AVURLAsset(url: video)
        _ = try await asset.load(.tracks)
        let renamed = folder.appendingPathComponent("renamed.mov")
        try FileManager.default.moveItem(at: video, to: renamed)

        do {
            try await export(asset, range(0.3, 1), merged: merged, to: "incomplete.mov", source: renamed)
            Issue.record("Exported without the timecode")
        } catch ExportError.incompleteTimecodeOrChapters {}
    }

    /// They are kept in MP4 files, too.
    @Test func missingSubtitlesDoNotSuggestMP4() async throws {
        let original = try await TestVideo.make(seconds: 2, withSubtitles: true)
        defer { try? FileManager.default.removeItem(at: original) }
        let video = try await TestVideo.exportWithHeaderFirst(AVURLAsset(url: original), as: .mov, in: folder)
        try TestVideo.moveFramesPastTheEnd(of: video, track: 1) { _ in 0 }
        for (name, type) in [("subtitles.mov", AVFileType.mov), ("subtitles.mp4", .mp4)] {
            do {
                try await export(AVURLAsset(url: video), range(0.5, 1), merged: false, to: name, type)
                Issue.record("Exported without the subtitles to \(name)")
            } catch ExportError.incompleteVideo {}
        }
    }

    /// Something else must have kept the export from working if it leaves out the timecode anyway.
    @Test func missingTimecodeOnlyCountsIfItIsExported() async throws {
        let original = try await TestVideo.make(seconds: 2, withTimecode: true)
        defer { try? FileManager.default.removeItem(at: original) }
        let video = try await TestVideo.exportWithHeaderFirst(AVURLAsset(url: original), as: .mov, in: folder)
        try TestVideo.moveFramesPastTheEnd(of: video, track: 1) { _ in 0 }
        for includesTimecode in [true, false] {
            #expect(try await KeyframeScanner.missingTimecodeOrChapters(
                AVURLAsset(url: video), in: [range(0.5, 1)], includesTimecode: includesTimecode)
                == (includesTimecode ? [.timecode] : []))
        }
    }

    /// Then MP4 wouldn't work either.
    @Test func missingTimecodeDoesNotSuggestMP4ForProRes() async throws {
        let original = try await TestVideo.make(seconds: 1, withTimecode: true, codec: .proRes422)
        defer { try? FileManager.default.removeItem(at: original) }
        let video = try await TestVideo.exportWithHeaderFirst(AVURLAsset(url: original), as: .mov, in: folder)
        try TestVideo.moveFramesPastTheEnd(of: video, track: 1) { _ in 0 }
        do {
            try await export(AVURLAsset(url: video), range(0.5, 0.8), merged: false, to: "prores.mov")
            Issue.record("Exported without the timecode")
        } catch ExportError.incompleteTimecode {}
    }

    /// Unlike timecode, merges with gaps keep them.
    @Test func missingChaptersDoNotSuggestAMergeForProRes() async throws {
        let original = try await TestVideo.make(seconds: 1, withTimecode: true, withChapters: true, codec: .proRes422)
        defer { try? FileManager.default.removeItem(at: original) }
        let video = try await TestVideo.exportWithHeaderFirst(AVURLAsset(url: original), as: .mov, in: folder)
        for track in [1, 2] { try TestVideo.moveFramesPastTheEnd(of: video, track: track) { _ in 0 } }
        do {
            try await export(AVURLAsset(url: video), range(0.5, 0.8), merged: false, to: "prores.mov")
            Issue.record("Exported without the chapters")
        } catch ExportError.incompleteVideo {}
    }

    /// The system gives the same error as for missing frames.
    @Test(arguments: [false, true])
    func aDisconnectedDiskIsNotCalledAnIncompleteVideo(merged: Bool) async throws {
        let volume = folder.appendingPathComponent("volume")
        defer {
            if FileManager.default.fileExists(atPath: volume.path) { try? hdiutil("detach", volume.path, "-force") }
        }
        // Not on the main thread, which other tests need.
        try await BlockingIO.runToEnd { [folder] in
            let disk = try makeDisk("disk", in: folder)
            try hdiutil("attach", disk.path, "-nobrowse", "-mountpoint", volume.path)
        }
        let video = volume.appendingPathComponent("holiday.mov")
        try FileManager.default.copyItem(at: source, to: video)
        let asset = AVURLAsset(url: video)
        // Reads what an export needs to know about the tracks, as if the disk went away during it.
        _ = try await Exporter.makeComposition(asset: asset, ranges: [range(0, 1)])
        try await BlockingIO.runToEnd { try hdiutil("detach", volume.path, "-force") }
        do {
            try await export(asset, range(0.5, 1.5), merged: merged, to: "out.mov")
            Issue.record("Exported without the disk")
        } catch ExportError.unreadableVideo(let name) {
            #expect(name == "holiday.mov")
        }
    }

    /// Before the file is written, or before it's moved into place. A session that is already writing goes on.
    @Test(arguments: [(false, false), (false, true), (true, false)])
    func theDiskCanBeRenamedDuringAnExport(merged: Bool, isWritten: Bool) async throws {
        let disk = try await BlockingIO.runToEnd { try RenamableDisk() }
        defer { disk.remove() }
        let video = disk.old.appendingPathComponent("holiday.mov")
        try FileManager.default.copyItem(at: source, to: video)
        let asset = AVURLAsset(url: video)
        // As when it was opened.
        _ = try await asset.load(.tracks)
        let output = disk.old.appendingPathComponent("a.mov")
        let workFolders = OSAllocatedUnfairLock<[URL]>(initialState: [])
        let makeWorkFolder = { @Sendable (url: URL) in
            let folder = try WorkFolders().make(for: url)
            workFolders.withLock { $0.append(folder) }
            if !isWritten { disk.rename() }
            return folder
        }
        let saved = if merged {
            try await Exporter.exportMerged(asset: asset, source: video, ranges: [range(0, 0.5), range(1, 1.5)],
                                            to: output, fileType: .mov, makeWorkFolder: makeWorkFolder) { _ in }.url
        } else {
            try await Exporter.export(asset: asset, source: video, timeRange: range(0, 1), to: output, fileType: .mov,
                                      makeWorkFolder: makeWorkFolder) { _ in
            } finish: { _ in
                try await BlockingIO.runToEnd { disk.rename() }
            }
        }
        #expect(saved.path == disk.new.appendingPathComponent("a.mov").path)
        #expect(abs(try await TestVideo.duration(of: saved) - 1) < 0.1)
        // Once written, it isn't exported again.
        #expect(workFolders.withLock { $0.count } == (isWritten ? 1 : 2))

        // Nothing is left behind on the disk, nor remembered.
        try await wait(for: "removal") {
            workFolders.withLock { $0 }.allSatisfy { folder in
                let path = folder.path.replacingOccurrences(of: disk.old.path, with: disk.new.path)
                return !FileManager.default.fileExists(atPath: path)
                    && !UserDefaults.standard.dictionaryRepresentation().keys.contains { $0.hasSuffix(folder.path) }
            }
        }
    }

    /// Timecode would be wrong after a gap, so it's only kept without one.
    @Test(arguments: [(1.0, true), (1.2, false)])
    func mergedExportKeepsTimecodeOnlyWithoutGaps(secondStart: Double, keepsTimecode: Bool) async throws {
        let rich = try await TestVideo.make(seconds: 2, withTimecode: true)
        defer { try? FileManager.default.removeItem(at: rich) }
        let output = folder.appendingPathComponent("timecode.mov")
        try await Exporter.exportMerged(asset: AVURLAsset(url: rich), ranges: [range(0.5, 1), range(secondStart, 1.5)],
                                        to: output, fileType: .mov) { _ in }

        let merged = AVURLAsset(url: output)
        let video = try #require(try await merged.loadTracks(withMediaType: .video).first)
        let timecodes = try await merged.loadTracks(withMediaType: .timecode)
        #expect(timecodes.count == (keepsTimecode ? 1 : 0))
        #expect(try await video.loadAssociatedTracks(ofType: .timecode).map(\.trackID) == timecodes.map(\.trackID))
    }

    @Test func aReadOnlyFolderFailsBeforeExporting() async throws {
        func setPermissions(_ mode: Int) throws {
            try FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: folder.path)
        }
        try setPermissions(0o500)
        defer { try? setPermissions(0o700) }

        let recorder = ProgressRecorder()
        do {
            try await Exporter.export(asset: AVURLAsset(url: source), timeRange: nil,
                                      to: folder.appendingPathComponent("holiday.mov"), fileType: .mov) {
                recorder.record($0)
            }
            Issue.record("The export succeeded")
        } catch let error as CocoaError {
            #expect(error.code == .fileWriteNoPermission)
            #expect(error.localizedDescription.contains("holiday.mov"))
        }
        // Progress is reported as soon as a session starts.
        #expect(recorder.last == nil)
    }

    @Test func aMissingFolderIsNamed() async throws {
        let missing = folder.appendingPathComponent("Renamed")
        do {
            try await Exporter.export(asset: AVURLAsset(url: source), timeRange: nil,
                                      to: missing.appendingPathComponent("holiday.mov"), fileType: .mov) { _ in }
            Issue.record("The export succeeded")
        } catch ExportError.folderNotFound(let name) {
            #expect(name == "Renamed")
        }
        #expect(!FileManager.default.fileExists(atPath: missing.path))
    }

    /// Some disks have no other place for the unfinished video than the export folder.
    @Test(arguments: [false, true])
    func theUnfinishedVideoIsRemovedFromAFolderMovedDuringTheExport(isReadAgain: Bool) async throws {
        let (before, after) = (folder.appendingPathComponent("Before"), folder.appendingPathComponent("After"))
        try FileManager.default.createDirectory(at: before, withIntermediateDirectories: false)
        do {
            try await Exporter.export(
                asset: AVURLAsset(url: self.source), timeRange: nil,
                to: before.appendingPathComponent("holiday.mov"), fileType: .mov,
                makeWorkFolder: { _ in
                    let workFolder = before.appendingPathComponent(".work", isDirectory: true)
                    try FileManager.default.createDirectory(at: workFolder, withIntermediateDirectories: false)
                    return workFolder
                },
                progress: { _ in },
                finish: { file in
                    try FileManager.default.moveItem(at: before, to: after)
                    if isReadAgain { _ = try await AVURLAsset(url: file).load(.tracks) }
                })
            Issue.record("The export succeeded")
        } catch ExportError.folderNotFound(let name) {
            #expect(name == "Before")
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath: after.path).isEmpty)
    }

    @Test func aFolderMovedDuringTheExportIsNamed() async throws {
        let destination = folder.appendingPathComponent("Before")
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: false)
        do {
            try await Exporter.export(asset: AVURLAsset(url: source), timeRange: nil,
                                      to: destination.appendingPathComponent("holiday.mov"), fileType: .mov,
                                      progress: { _ in }) { _ in
                try FileManager.default.moveItem(at: destination, to: self.folder.appendingPathComponent("After"))
            }
            Issue.record("The export succeeded")
        } catch ExportError.folderNotFound(let name) {
            #expect(name == "Before")
        }
    }

    /// MP4 files leave out the chapters, which are a text track like the subtitles.
    @Test(arguments: [(AVFileType.mov, "mov"), (.mp4, "mp4")])
    func mergedExportKeepsSubtitleNamesBesideChapters(type: AVFileType, ext: String) async throws {
        let video = try await TestVideo.make(seconds: 2, withChapters: true, withSubtitles: true)
        defer { try? FileManager.default.removeItem(at: video) }
        let movie = AVMutableMovie(url: video)
        let texts = try await movie.loadTracks(withMediaType: .text)
        try #require(texts.count == 2)
        for (track, name) in zip(texts, ["Chapters", "Subtitles"]) {
            track.metadata = [TestVideo.metadataItem(.quickTimeUserDataTrackName, name)]
        }
        try movie.writeHeader(to: video, fileType: .mov, options: .addMovieHeaderToDestination)

        let output = folder.appendingPathComponent("merged.\(ext)")
        try await Exporter.exportMerged(asset: AVURLAsset(url: video), ranges: [range(0.2, 0.6), range(0.8, 1.2)],
                                        to: output, fileType: type) { _ in }
        var names: [String?] = []
        let merged = AVURLAsset(url: output)
        for track in try await merged.loadTracks(withMediaType: .text) {
            names.append(try await track.load(.metadata).first?.load(.stringValue))
        }
        #expect(names == (type == .mov ? ["Chapters", "Subtitles"] : ["Subtitles"]))
    }

    /// The video starts with a silent track that ends before the merged ranges, so tracks are
    /// numbered differently in the export.
    @Test func mergedExportKeepsTrackNamesAndLanguageChoices() async throws {
        let silence = folder.appendingPathComponent("silence.caf")
        try TestVideo.writeSilence(to: silence)
        let movieURL = folder.appendingPathComponent("languages.mov")
        try await TestVideo.combine([(silence, .audio), (source, .video), (silence, .audio), (silence, .audio)],
                                    to: movieURL) { i, track in
            if i == 0 { track.removeTimeRange(range(0.1, 1)) }
            track.languageCode = i == 3 ? "jpn" : "eng"
            track.isEnabled = i != 3
        }
        let movie = AVMutableMovie(url: movieURL)
        let audio = try await movie.loadTracks(withMediaType: .audio)
        try #require(audio.count == 3)
        for track in audio.dropFirst() { track.alternateGroupID = 1 }
        audio[0].metadata = [TestVideo.metadataItem(.quickTimeUserDataTrackName, "Intro")]
        audio[1].metadata = [TestVideo.metadataItem(.quickTimeUserDataTrackName, "Main")]
        audio[2].metadata = [TestVideo.metadataItem(.quickTimeUserDataTrackName, "Commentary"),
                             TestVideo.metadataItem(.quickTimeUserDataTaggedCharacteristic, "public.auxiliary-content")]
        try movie.writeHeader(to: movieURL, fileType: .mov, options: .addMovieHeaderToDestination)

        // Names are stored differently in MP4, so also merge from there.
        let early = [range(0, 0.2), range(0.3, 0.5)], late = [range(0.2, 0.6), range(0.7, 0.9)]
        let exports: [(input: String, output: String, type: AVFileType, ranges: [CMTimeRange])] = [
            ("languages.mov", "a.mov", .mov, late), ("languages.mov", "b.mp4", .mp4, late),
            ("b.mp4", "c.m4v", .m4v, early), ("b.mp4", "d.mov", .mov, early),
        ]
        for (input, name, type, ranges) in exports {
            let output = folder.appendingPathComponent(name)
            try await Exporter.exportMerged(asset: AVURLAsset(url: folder.appendingPathComponent(input)),
                                            ranges: ranges, to: output, fileType: type) { _ in }
            let merged = AVURLAsset(url: output)
            let tracks = try await merged.loadTracks(withMediaType: .audio)
            #expect(tracks.count == 2)
            var names: [String?] = []
            var areAuxiliary: [Bool] = []
            for track in tracks {
                names.append(try await track.load(.metadata).first?.load(.stringValue))
                areAuxiliary.append(try await track.load(.mediaCharacteristics).contains(.isAuxiliaryContent))
            }
            #expect(names == ["Main", "Commentary"])
            #expect(areAuxiliary == [false, true])
            #expect(try await merged.loadMediaSelectionGroup(for: .audible)?.options.count == 2)
            #expect(try await merged.loadTracks(withMediaType: .video).count == 1)
            let duration = ranges.reduce(0) { $0 + $1.duration.seconds }
            #expect(isApproximately(try await TestVideo.duration(of: output), duration, tolerance: 0.1))
            // The frames can still be decoded.
            _ = try await TestVideo.grayLevel(of: output, at: CMTime(value: 3, timescale: 10))
        }
    }

    /// PNG artwork on a track makes the track unreadable when it's written to an MP4 header.
    @Test(arguments: [(AVFileType.mov, "mov"), (.mp4, "mp4")])
    func mergedExportStaysReadableWithTrackArtwork(type: AVFileType, ext: String) async throws {
        let bitmap = try #require(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 8, pixelsHigh: 8, bitsPerSample: 8,
                                                   samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                                   colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        let artwork = AVMutableMetadataItem()
        artwork.identifier = .quickTimeMetadataArtwork
        artwork.dataType = kCMMetadataBaseDataType_PNG as String
        artwork.value = try #require(bitmap.representation(using: .png, properties: [:])) as NSData
        let movie = AVMutableMovie(url: source)
        for track in try await movie.load(.tracks) {
            track.metadata = [TestVideo.metadataItem(.quickTimeUserDataTrackName, "Main"), artwork]
        }
        try movie.writeHeader(to: source, fileType: .mov, options: .addMovieHeaderToDestination)

        let output = folder.appendingPathComponent("artwork.\(ext)")
        try await Exporter.exportMerged(asset: AVURLAsset(url: source), ranges: [range(0.2, 0.6), range(0.8, 1.2)],
                                        to: output, fileType: type) { _ in }
        let track = try #require(try await AVURLAsset(url: output).loadTracks(withMediaType: .video).first)
        #expect(try await track.load(.metadata).first?.load(.stringValue) == "Main")
        #expect(isApproximately(try await TestVideo.duration(of: output), 0.8, tolerance: 0.1))
    }

    /// Some tools write track names as plain bytes in a `name` atom.
    @Test(arguments: [(AVFileType.mov, "mov"), (.mp4, "mp4")])
    func exportsKeepPlainTrackNames(type: AVFileType, ext: String) async throws {
        let input = folder.appendingPathComponent("input.\(ext)")
        try await Exporter.export(asset: AVURLAsset(url: source), timeRange: nil, to: input, fileType: type) { _ in }
        let identifier = AVMetadataIdentifier(type == .mov ? "udta/name" : "uiso/name")
        let item = AVMutableMetadataItem()
        item.identifier = identifier
        item.dataType = (type == .mov ? kCMMetadataBaseDataType_UTF8 : kCMMetadataBaseDataType_RawData) as String
        item.value = type == .mov ? "QWXZQW" as NSString : Data("QWXZQW".utf8) as NSData
        let movie = AVMutableMovie(url: input)
        let video = try #require(try await movie.loadTracks(withMediaType: .video).first)
        video.metadata = [item]
        try movie.writeHeader(to: input, fileType: type, options: .addMovieHeaderToDestination)
        // AVFoundation only writes ASCII here, so put in a name of the same length, 6 bytes.
        var bytes = try Data(contentsOf: input)
        let placeholder = try #require(bytes.range(of: Data("QWXZQW".utf8), options: .backwards))
        bytes.replaceSubrange(placeholder, with: Data("解説".utf8))
        try bytes.write(to: input)
        let written = try #require(try await AVURLAsset(url: input).loadTracks(withMediaType: .video).first)
        try #require(try await written.load(.metadata).map(\.identifier) == [identifier])

        for (outputType, outputExt) in [(AVFileType.mov, "mov"), (.mp4, "mp4"), (.m4v, "m4v")] {
            let output = folder.appendingPathComponent("merged.\(outputExt)")
            try await Exporter.exportMerged(asset: AVURLAsset(url: input), ranges: [range(0.2, 0.6), range(0.8, 1.2)],
                                            to: output, fileType: outputType) { _ in }
            let track = try #require(try await AVURLAsset(url: output).loadTracks(withMediaType: .video).first)
            #expect(try await track.load(.metadata).first?.load(.stringValue) == "解説")
        }
        // Otherwise the system keeps the atom itself, as MP4 and M4V use the same one.
        let others = type == .mov ? [(AVFileType.mp4, "mp4"), (.m4v, "m4v")] : [(.mov, "mov")]
        for (outputType, outputExt) in others {
            let output = folder.appendingPathComponent("separate.\(outputExt)")
            try await Exporter.export(asset: AVURLAsset(url: input), timeRange: range(0.2, 0.6),
                                      to: output, fileType: outputType) { _ in }
            let exported = AVURLAsset(url: output)
            let track = try #require(try await exported.loadTracks(withMediaType: .video).first)
            let names = try await track.load(.metadata)
            #expect(names.count == 1)
            #expect(try await names.first?.load(.stringValue) == "解説", "\(outputExt)")
            #expect(isApproximately(try await TestVideo.duration(of: output), 0.4, tolerance: 0.1))
            _ = try await TestVideo.grayLevel(of: output, at: CMTime(value: 2, timescale: 10))
        }
    }

    /// The first audio track is silent in the merged ranges, so it's left out of the export.
    @Test func mergedExportKeepsNamesBesideATrackWithAGap() async throws {
        let silence = folder.appendingPathComponent("silence.caf")
        try TestVideo.writeSilence(to: silence)
        let movieURL = folder.appendingPathComponent("gap.mov")
        try await TestVideo.combine([(source, .video), (silence, .audio), (silence, .audio)], to: movieURL) { i, track in
            if i == 1 { track.insertEmptyTimeRange(range(0.3, 1.3)) }
        }
        let movie = AVMutableMovie(url: movieURL)
        for (track, name) in zip(try await movie.loadTracks(withMediaType: .audio), ["First", "Second"]) {
            track.metadata = [TestVideo.metadataItem(.quickTimeUserDataTrackName, name)]
        }
        try movie.writeHeader(to: movieURL, fileType: .mov, options: .addMovieHeaderToDestination)

        let output = folder.appendingPathComponent("merged.mov")
        try await Exporter.exportMerged(asset: AVURLAsset(url: movieURL), ranges: [range(0.5, 0.7), range(0.75, 0.95)],
                                        to: output, fileType: .mov) { _ in }
        let tracks = try await AVURLAsset(url: output).loadTracks(withMediaType: .audio)
        try #require(tracks.count == 1)
        #expect(try await tracks[0].load(.metadata).first?.load(.stringValue) == "Second")
    }

    /// The system would save a file of no length.
    @Test(arguments: [AVFileType.mov, .mp4], [false, true])
    func aPartWithoutPictureAndSoundIsNotSaved(type: AVFileType, merged: Bool) async throws {
        let video = try await TestVideo.makeWithGap(from: source, in: folder)
        let asset = AVURLAsset(url: video)
        func export(_ ranges: [CMTimeRange]) async throws -> URL {
            let output = folder.appendingPathComponent("output.\(type == .mov ? "mov" : "mp4")")
            return merged
                ? try await Exporter.exportMerged(asset: asset, ranges: ranges, to: output, fileType: type) { _ in }.url
                : try await Exporter.export(asset: asset, timeRange: ranges[0], to: output, fileType: type) { _ in }
        }
        let before = try FileManager.default.contentsOfDirectory(atPath: folder.path)
        let error = await #expect(throws: ExportError.self) {
            _ = try await export([range(0.6, 0.8), range(1, 1.4)])
        }
        #expect(error?.errorDescription == ExportError.noPictureOrSound.errorDescription)
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path) == before)

        // A gap next to a picture is part of the video.
        let saved = try await export([range(0.6, 1.8)])
        #expect(isApproximately(try await TestVideo.duration(of: saved), 1.2, tolerance: 0.1))
    }

    @Test(arguments: [(AVFileType.mov, "mov"), (.mp4, "mp4")])
    func aMovieHeaderCanBeRestored(type: AVFileType, ext: String) async throws {
        let file = folder.appendingPathComponent("header.\(ext)")
        try await Exporter.export(asset: AVURLAsset(url: source), timeRange: nil, to: file, fileType: type) { _ in }
        let original = try Data(contentsOf: file)
        let backup = try MovieHeaderBackup(of: file)

        let movie = AVMutableMovie(url: file)
        for track in try await movie.load(.tracks) {
            track.metadata = [TestVideo.metadataItem(.quickTimeUserDataTrackName, String(repeating: "Name", count: 2000))]
        }
        try movie.writeHeader(to: file, fileType: type, options: .addMovieHeaderToDestination)
        #expect(try Data(contentsOf: file) != original)
        try backup.restore(to: file)
        #expect(try Data(contentsOf: file) == original)
    }

    /// Shared folders may let files be added but not deleted.
    @Test func anAddOnlyFolderOnlyGetsTheExport() async throws {
        func chmod(_ arguments: String...) throws { try run("/bin/chmod", arguments + [folder.path]) }
        defer { try? chmod("-R", "-N") }
        try chmod("+a", "everyone deny delete_child")
        try chmod("+a", "everyone deny delete,file_inherit")

        try await Exporter.export(asset: AVURLAsset(url: source), timeRange: nil,
                                  to: folder.appendingPathComponent("a.mov"), fileType: .mov) { _ in }
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path) == ["a.mov"])
    }

    @Test func exportInAnAlreadyCancelledTaskThrowsCancellation() async throws {
        let output = folder.appendingPathComponent("cancelled.mov")
        let asset = AVURLAsset(url: source)
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            try await Exporter.export(asset: asset, timeRange: nil, to: output, fileType: .mov) { _ in }
        }
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(!FileManager.default.fileExists(atPath: output.path))
    }

    @Test func cancellingBeforeTheFileIsInPlaceLeavesNothing() async throws {
        let output = folder.appendingPathComponent("cancelled.mov")
        let asset = AVURLAsset(url: source)
        let recorder = ProgressRecorder()
        let countBefore = OSAllocatedUnfairLock(initialState: 0)
        let task = Task {
            try await Exporter.export(asset: asset, timeRange: nil, to: output, fileType: .mov) {
                recorder.record($0)
            } finish: { _ in
                withUnsafeCurrentTask { $0?.cancel() }
                countBefore.withLock { $0 = recorder.all.count }
            }
        }
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path).isEmpty)
        // The last one before may already be 1, as the video itself is complete.
        #expect(recorder.all.count == countBefore.withLock { $0 })
    }

    @Test func theWorkFolderIsRemovedAfterASuccessfulExport() async throws {
        let made = OSAllocatedUnfairLock<URL?>(initialState: nil)
        try await Exporter.export(asset: AVURLAsset(url: source), timeRange: nil,
                                  to: folder.appendingPathComponent("a.mov"), fileType: .mov,
                                  makeWorkFolder: { url in
            let workFolder = try WorkFolders().make(for: url)
            made.withLock { $0 = workFolder }
            return workFolder
        }) { _ in }
        let workFolder = try #require(made.withLock { $0 })
        try await wait(for: "removal") { !FileManager.default.fileExists(atPath: workFolder.path) }
    }

    /// Another app may take the name while the export runs.
    @Test func aTakenDestinationIsKeptAndTheExportGetsAnotherName() async throws {
        let output = folder.appendingPathComponent("taken.mov")
        try Data("someone else's".utf8).write(to: output)
        let saved = try await Exporter.export(asset: AVURLAsset(url: source), timeRange: nil,
                                              to: output, fileType: .mov) { _ in }
        #expect(saved.lastPathComponent == "taken 2.mov")
        #expect(isApproximately(try await TestVideo.duration(of: saved), 2, tolerance: 0.1))
        #expect(try Data(contentsOf: output) == Data("someone else's".utf8))
    }

    /// Only the name of the video is shortened then.
    @Test(arguments: [false, true])
    func aLongTakenNameKeepsItsEnding(merged: Bool) async throws {
        let suffix = merged ? "-cut" : "-00.00.00.000-00.00.01.000"
        let asset = AVURLAsset(url: source)
        let output = Exporter.uniqueURL(in: folder, baseName: String(repeating: "a", count: 255), suffix: suffix,
                                        ext: "mov")
        for number in 2...3 {
            // Taken after the name was chosen.
            try? Data().write(to: output, options: .withoutOverwriting)
            let saved = try await export(asset, range(0.5, 1), merged: merged, to: output.lastPathComponent,
                                         suffix: suffix)
            #expect(saved.lastPathComponent.hasSuffix("a\(suffix) \(number).mov"), "\(saved.lastPathComponent)")
        }
    }

    /// Cancelling between creating and starting the session used to crash the app.
    @Test func cancellingAroundTheStartNeverCrashesOrLeavesAFile() async throws {
        let asset = AVURLAsset(url: source)
        for i in 0..<40 {
            let output = folder.appendingPathComponent("race-\(i).mov")
            let task = Task {
                try await Exporter.export(asset: asset, timeRange: nil, to: output, fileType: .mov) { _ in }
            }
            if i > 0 { try await Task.sleep(nanoseconds: UInt64(i) * 100_000) }
            task.cancel()
            do {
                _ = try await task.value   // It may finish before the cancellation arrives.
            } catch {
                #expect(error is CancellationError)
                #expect(!FileManager.default.fileExists(atPath: output.path))
            }
        }
    }
}

/// Thread-safe sink for progress callbacks.
final class ProgressRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [Double] = []

    func record(_ value: Double) {
        lock.lock(); values.append(value); lock.unlock()
    }

    var all: [Double] {
        lock.lock(); defer { lock.unlock() }
        return values
    }

    var last: Double? { all.last }
}
