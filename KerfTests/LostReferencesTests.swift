import AVFoundation
import Testing
@testable import Kerf

struct LostReferencesTests {
    /// The keyframes are at 0 and 2 s.
    @Test(arguments: [false, true])
    func exportsWithoutNeededFramesAreNotSaved(isMerge: Bool) async throws {
        let folder = try TestVideo.makeTemporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let asset = AVURLAsset(url: try TestVideo.makeAV1(in: folder))
        try #require(try await asset.load(.isPlayable), "This Mac can't play AV1")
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
        try #require(try await asset.load(.isPlayable), "This Mac can't play AV1")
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

    /// How many pictures can be decoded.
    private func countPictures(in video: URL) async throws -> Int {
        let asset = AVURLAsset(url: video)
        let track = try #require(try await asset.loadTracks(withMediaType: .video).first)
        let reader = try AVAssetReader(asset: asset)
        let format = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: format)
        reader.add(output)
        try #require(reader.startReading())
        var count = 0
        while let sample = output.copyNextSampleBuffer() { count += sample.imageBuffer == nil ? 0 : 1 }
        return count
    }

    /// The keyframe before a range is often in another edit then. The part from 1.2 s lasts 1.5 s, and the keyframes
    /// are at 0 and 1.83 s.
    @Test(arguments: [false, true], [false, true])
    func exportsOfVideosAtAChangedSpeedShowPictures(isMerge: Bool, saysWhichFramesAreNeeded: Bool) async throws {
        let folder = try TestVideo.makeTemporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let source = try TestVideo.makeAV1(saysWhichFramesAreNeeded: saysWhichFramesAreNeeded, in: folder)
        let movie = AVMutableMovie(url: source)
        let track = try #require(try await movie.loadTracks(withMediaType: .video).first)
        track.scaleTimeRange(range(1.2, 3.1), toDuration: CMTime(value: 3, timescale: 2))
        let video = folder.appendingPathComponent("speed.mov")
        try FileManager.default.copyItem(at: source, to: video)
        try movie.writeHeader(to: video, fileType: .mov, options: .addMovieHeaderToDestination)

        let asset = AVURLAsset(url: video)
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
                #expect(try await countPictures(in: output) >= 4, "from \(start) s")
            } catch ExportError.startsBetweenKeyframes {
            } catch ExportError.changedSpeed {}
        }
        // Only the first one starts at a keyframe.
        #expect(saysWhichFramesAreNeeded ? saved == [0] : saved.contains(0) && saved.contains(3), "\(saved)")
    }
}
