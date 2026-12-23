import AVFoundation
import Foundation
import Testing
@testable import Kerf

final class KeyframeScannerTests {
    let source: URL

    init() async throws {
        source = try await TestVideo.make(seconds: 2, fps: 30, keyframeInterval: 15)
    }

    deinit {
        try? FileManager.default.removeItem(at: source)
    }

    private func scan(_ url: URL? = nil) async throws -> [Double] {
        let asset = AVURLAsset(url: url ?? source)
        let track = try #require(try await asset.loadTracks(withMediaType: .video).first)
        return try await KeyframeScanner.scan(asset: asset, track: track).map(\.seconds)
    }

    private func range(_ start: Double, _ end: Double) -> CMTimeRange {
        CMTimeRange(start: CMTime(seconds: start, preferredTimescale: 600),
                    end: CMTime(seconds: end, preferredTimescale: 600))
    }

    private func expect(_ keyframes: [Double], toMatch expected: [Double]) {
        #expect(keyframes.count == expected.count, "\(keyframes), expected \(expected)")
        for (a, b) in zip(keyframes, expected) {
            #expect(isApproximately(a, b, tolerance: 0.002), "\(keyframes), expected \(expected)")
        }
    }

    /// A precise cut hides the frames before its start with an edit list.
    @Test func keyframesFollowTheEditListOfAPreciseCut() async throws {
        let output = FileManager.default.temporaryDirectory.appendingPathComponent("kerf-test-\(UUID()).mov")
        defer { try? FileManager.default.removeItem(at: output) }
        try await Exporter.export(asset: AVURLAsset(url: source), timeRange: range(0.7, 1.9),
                                  to: output, fileType: .mov) { _ in }

        let expected = try await scan().filter { $0 >= 0.7 && $0 < 1.9 }.map { $0 - 0.7 }
        try #require(!expected.isEmpty)
        expect(try await scan(output), toMatch: expected)
    }

    @Test func keyframesFollowAnEditListWithSeveralEdits() async throws {
        let composition = try await Exporter.makeComposition(asset: AVURLAsset(url: source),
                                                             ranges: [range(0.2, 0.7), range(1.2, 1.9)])
        let output = FileManager.default.temporaryDirectory.appendingPathComponent("kerf-test-\(UUID()).mov")
        defer { try? FileManager.default.removeItem(at: output) }
        try await Exporter.export(asset: composition, timeRange: nil, to: output, fileType: .mov) { _ in }

        let all = try await scan()
        let expected = all.filter { $0 >= 0.2 && $0 < 0.7 }.map { $0 - 0.2 }
            + all.filter { $0 >= 1.2 && $0 < 1.9 }.map { $0 - 1.2 + 0.5 }
        try #require(expected.count >= 2)
        expect(try await scan(output), toMatch: expected)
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
