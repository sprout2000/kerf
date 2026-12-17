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

    private func scan() async throws -> [Double] {
        let asset = AVURLAsset(url: source)
        let track = try #require(try await asset.loadTracks(withMediaType: .video).first)
        return try await KeyframeScanner.scan(asset: asset, track: track)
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
