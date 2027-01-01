import AVFoundation
import Testing
@testable import Kerf

/// Only some Macs have a decoder for AV1. The virtual ones of GitHub Actions don't, but say that they do.
@Suite(.enabled("This Mac can't play AV1") { try await canDecodeAV1() })
struct LostReferencesTests {
    /// The keyframes are at 0 and 2 s.
    @Test(arguments: [false, true])
    func exportsWithoutNeededFramesAreNotSaved(isMerge: Bool) async throws {
        let folder = try TestVideo.makeTemporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let asset = AVURLAsset(url: try TestVideo.makeAV1(in: folder))
        let output = folder.appendingPathComponent("cut.mp4")
        func export(from start: Double) async throws {
            if isMerge {
                try await Exporter.exportMerged(asset: asset, ranges: [range(0, 0.5), range(start, start + 1)],
                                                to: output, fileType: .mp4) { _ in }
            } else {
                try await Exporter.export(asset: asset, timeRange: range(start, start + 1), to: output,
                                          fileType: .mp4) { _ in }
            }
        }
        for start in [1, 1.05, 3] {
            do {
                try await export(from: start)
                Issue.record("Saved from \(start) s")
            } catch ExportError.startsBetweenKeyframes {}
            #expect(!FileManager.default.fileExists(atPath: output.path))
        }
        try await export(from: 2)
        #expect(FileManager.default.fileExists(atPath: output.path))
    }

    @Test func completeExportsAreSaved() async throws {
        let folder = try TestVideo.makeTemporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let asset = AVURLAsset(url: try TestVideo.makeAV1(saysWhichFramesAreNeeded: false, in: folder))
        for start in [1, 1.05, 2, 3] {
            let output = folder.appendingPathComponent("cut-\(start).mp4")
            try await Exporter.export(asset: asset, timeRange: range(start, start + 1), to: output,
                                      fileType: .mp4) { _ in }
        }
        try await Exporter.exportMerged(asset: asset, ranges: [range(0.5, 1), range(1.5, 2.5), range(3, 4)],
                                        to: folder.appendingPathComponent("merged.mp4"), fileType: .mp4) { _ in }
    }

    /// Its keyframes may be elsewhere than those of the video that is shown.
    @Test(arguments: [false, true])
    func onlyVideoThatIsShownIsChecked(isShown: Bool) async throws {
        let folder = try TestVideo.makeTemporaryFolder()
        let video = try await TestVideo.make(seconds: 4)
        defer { [folder, video].forEach { try? FileManager.default.removeItem(at: $0) } }
        let source = folder.appendingPathComponent("two.mov")
        try await TestVideo.combine([(video, .video), (TestVideo.makeAV1(in: folder), .video)], to: source) { i, track in
            track.isEnabled = i == 0 || isShown
        }
        let output = folder.appendingPathComponent("cut.mov")
        do {
            try await Exporter.export(asset: AVURLAsset(url: source), timeRange: range(1, 2), to: output,
                                      fileType: .mov) { _ in }
            #expect(!isShown)
        } catch ExportError.startsBetweenKeyframes {
            #expect(isShown)
        }
    }

    /// The keyframe before a range is often in another edit then. The part from 1.2 s lasts 1.5 s, and the keyframes
    /// are at 0 and 1.83 s.
    @Test(arguments: [false, true], [false, true])
    func exportsOfVideosAtAChangedSpeedShowPictures(isMerge: Bool, saysWhichFramesAreNeeded: Bool) async throws {
        let folder = try TestVideo.makeTemporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let source = try TestVideo.makeAV1(saysWhichFramesAreNeeded: saysWhichFramesAreNeeded, in: folder)
        let asset = AVURLAsset(url: try await withChangedSpeed(source, for: CMTime(value: 3, timescale: 2), in: folder))
        var saved: [Double] = []
        for start in [0, 1.2, 1.35, 2.85, 3] {
            let output = folder.appendingPathComponent("\(start).mov")
            let part = range(start, start + 0.5)
            do {
                if isMerge {
                    try await Exporter.exportMerged(asset: asset, ranges: [part], to: output, fileType: .mov) { _ in }
                } else {
                    try await Exporter.export(asset: asset, timeRange: part, to: output, fileType: .mov) { _ in }
                }
                saved.append(start)
                let format = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
                #expect(try await TestVideo.samples(of: output, .video, decodedAs: format).count >= 4, "from \(start) s")
            } catch ExportError.startsBetweenKeyframes {
            } catch ExportError.changedSpeed {}
        }
        // Only the first one starts at a keyframe.
        #expect(saysWhichFramesAreNeeded ? saved == [0] : saved.contains(0) && saved.contains(3), "\(saved)")
    }

    /// The part from 1.2 to 3.1 s lasts for this long.
    private func withChangedSpeed(_ source: URL, for duration: CMTime, in folder: URL) async throws -> URL {
        let movie = AVMutableMovie(url: source)
        let track = try #require(try await movie.loadTracks(withMediaType: .video).first)
        track.scaleTimeRange(range(1.2, 3.1), toDuration: duration)
        let video = folder.appendingPathComponent("speed.mov")
        try FileManager.default.copyItem(at: source, to: video)
        try movie.writeHeader(to: video, fileType: .mov, options: .addMovieHeaderToDestination)
        return video
    }

    /// The first frame is then shown for less than the differences that are ignored.
    @Test func exportsThatStartRightBeforeAFrameEndsAreSaved() async throws {
        let folder = try TestVideo.makeTemporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let asset = AVURLAsset(url: try TestVideo.makeAV1(correctly: true, in: folder))
        for (i, start) in [1.0995, 1.0999, 1.1, 1.1995, 1.2995].enumerated() {
            let output = folder.appendingPathComponent("\(i).mov")
            let part = CMTimeRange(start: CMTime(seconds: start, preferredTimescale: 90_000), end: CMTime(value: 2, timescale: 1))
            await #expect(throws: Never.self, "from \(start) s") {
                try await Exporter.export(asset: asset, timeRange: part, to: output, fileType: .mov) { _ in }
            }
        }
    }

    /// Frames there start a little later than on the timeline, so the range ends just after the next one starts.
    @Test func mergesWithAPartThatEndsAtAChangedSpeedAreSaved() async throws {
        let folder = try TestVideo.makeTemporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let source = try TestVideo.makeAV1(correctly: true, in: folder)
        let asset = AVURLAsset(url: try await withChangedSpeed(source, for: CMTime(value: 11, timescale: 10), in: folder))
        let shown = try #require(try await asset.loadTracks(withMediaType: .video).first)
        let frames = try await FrameStepper.Source(shown, duration: asset.load(.duration)).frames()
        var end = CMTime(value: 13, timescale: 10)
        for i in 0..<6 {
            end = frames.time(from: end, by: 1)
            let output = folder.appendingPathComponent("\(i).mov")
            await #expect(throws: Never.self, "up to \(end.seconds) s") {
                try await Exporter.exportMerged(
                    asset: asset, ranges: [CMTimeRange(start: CMTime(value: 7, timescale: 10), end: end), range(2.5, 3)],
                    to: output, fileType: .mov) { _ in }
            }
        }
    }
}

private func canDecodeAV1() async throws -> Bool {
    let folder = try TestVideo.makeTemporaryFolder()
    defer { try? FileManager.default.removeItem(at: folder) }
    let asset = AVURLAsset(url: try TestVideo.makeAV1(in: folder))
    let track = try #require(try await asset.loadTracks(withMediaType: .video).first)
    let reader = try AVAssetReader(asset: asset)
    let output = AVAssetReaderTrackOutput(
        track: track, outputSettings: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA])
    reader.add(output)
    defer { reader.cancelReading() }
    return reader.startReading() && output.copyNextSampleBuffer()?.imageBuffer != nil
}
