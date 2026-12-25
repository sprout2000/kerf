import AVFoundation
import Foundation
import Testing
@testable import Kerf

final class KeyframeScannerTests {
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

    private func scan(_ url: URL? = nil) async throws -> [Double] {
        let asset = AVURLAsset(url: url ?? source)
        let track = try #require(try await asset.loadTracks(withMediaType: .video).first)
        return try await KeyframeScanner.scan(asset: asset, track: track).map(\.seconds)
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
        let video = try await exportWithHeaderFirst(AVURLAsset(url: source))
        // The whole file can be scanned, so only the missing frames can make it fail.
        #expect(try await scan(video).count >= 4)
        try keepFrames(kept, of: video)
        await #expect(throws: (any Error).self) { try await self.scan(video) }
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
        let video = try await exportWithHeaderFirst(composition)
        _ = try await scan(video)
        try keepFrames(0.9, of: video)
        await #expect(throws: (any Error).self) { try await self.scan(video) }
    }

    /// With the header first, the file can still be opened without its last frames.
    private func exportWithHeaderFirst(_ asset: AVAsset) async throws -> URL {
        let output = folder.appendingPathComponent("incomplete.mp4")
        let session = try #require(AVAssetExportSession(asset: asset, presetName: AVAssetExportPresetPassthrough))
        session.outputURL = output
        session.outputFileType = .mp4
        session.shouldOptimizeForNetworkUse = true
        await session.export()
        try #require(session.status == .completed)
        return output
    }

    private func keepFrames(_ kept: Double, of video: URL) throws {
        let data = try Data(contentsOf: video)
        let header = try #require(data.range(of: Data("moov".utf8)))
        let frames = try #require(data.range(of: Data("mdat".utf8), in: header.upperBound..<data.endIndex))
        let end = frames.upperBound + Int(Double(data.endIndex - frames.upperBound) * kept)
        try data[..<end].write(to: video)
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
