import AVFoundation

/// Reading a transport stream to its end sometimes makes the system lose the last frame for everything that uses
/// the same asset: steps can't reach it, and merged exports leave it out. So whatever reads that far needs an
/// asset of its own.
enum TransportStream {
    /// A new asset for the same stream. Nil for other files, which don't have the problem, and if it can't be opened,
    /// such as after the disk was renamed. The file may also have been replaced, or have grown, since `asset` was
    /// loaded. The right frames matter more than the last one. `url` is where the file is now, if it may have moved.
    static func ownAsset(for asset: AVAsset, at url: URL? = nil) async throws -> AVURLAsset? {
        guard let asset = asset as? AVURLAsset,
              let track = try await asset.loadTracks(withMediaType: .video).first,
              try await isStream(track),
              let other = Exporter.anotherAsset(for: url ?? asset.url, number: 3) else { return nil }
        let isSame = try? await BlockingIO.run(givingUpAfter: .zero) {
            try await contents(of: other) == contents(of: asset)
        }
        try Task.checkCancellation()
        return isSame == true ? other : nil
    }

    /// Whether exporting this may read the stream to its end. Opening it again takes a while if it's long, so
    /// other exports don't. The system can read a little further than it's asked to.
    static func mayReachEnd(_ ranges: [CMTimeRange], of asset: AVAsset) async throws -> Bool {
        let end = try await asset.load(.duration).seconds - 10
        return ranges.contains { $0.end.seconds > end }
    }

    private static func isStream(_ track: AVAssetTrack) async throws -> Bool {
        try await BlockingIO.run { _ in
            guard let sample = track.makeSampleCursorAtFirstSampleInDecodeOrder() else { return false }
            // See `KeyframeScanner.isMissing`.
            return sample.currentSampleStorageRange.offset < 0
        }
    }

    private struct Content: Equatable {
        var id: CMPersistentTrackID
        var type: AVMediaType
        var range: CMTimeRange
        /// Tells apart videos of the same length. The system doesn't know the size of the frames in a stream.
        var dataRate: Float
    }

    private static func contents(of asset: AVURLAsset) async throws -> [Content] {
        var contents: [Content] = []
        for track in try await asset.load(.tracks) {
            let (range, dataRate) = try await track.load(.timeRange, .estimatedDataRate)
            contents.append(Content(id: track.trackID, type: track.mediaType, range: range, dataRate: dataRate))
        }
        return contents
    }
}
