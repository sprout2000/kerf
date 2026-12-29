import AVFoundation

/// Reading a transport stream to its end sometimes makes the system lose the last frame for everything that uses
/// the same asset: steps can't reach it, and merged exports leave it out. So whatever reads that far needs an
/// asset of its own.
enum TransportStream {
    /// A new asset for the same stream. Nil for other files, which don't have the problem, and if it can't be opened,
    /// such as after the disk was renamed. The file may also have been replaced, or have grown, since `asset` was
    /// loaded. The right frames matter more than the last one. `url` is where the file is now, if it may have moved.
    ///
    /// Also nil if only `ranges` are read, and they're far from the end: opening a long stream takes a while.
    /// `number` is that of `Exporter.anotherAsset`.
    static func ownAsset(for asset: AVAsset, reading ranges: [CMTimeRange]? = nil,
                         at url: URL? = nil, number: Int = 3) async throws -> AVURLAsset? {
        if let ranges, try await !mayReachEnd(ranges, of: asset) { return nil }
        guard let asset = asset as? AVURLAsset,
              let track = try await asset.loadTracks(withMediaType: .video).first,
              try await isStream(track),
              let other = Exporter.anotherAsset(for: url ?? asset.url, number: number) else { return nil }
        let isSame = try? await BlockingIO.run(givingUpAfter: .zero) {
            try await contents(of: other) == contents(of: asset)
        }
        try Task.checkCancellation()
        return isSame == true ? other : nil
    }

    /// Of the video, as sound can go on after it. The system can read a little further than it's asked to.
    static func mayReachEnd(_ ranges: [CMTimeRange], of asset: AVAsset) async throws -> Bool {
        for track in try await asset.loadTracks(withMediaType: .video) {
            let end = try await track.load(.timeRange).end.seconds - 10
            if ranges.contains(where: { $0.end.seconds > end }) { return true }
        }
        return false
    }

    static func isStream(_ track: AVAssetTrack) async throws -> Bool {
        try await BlockingIO.run { _ in splitsFrames(track) }
    }

    /// Whether the format splits frames up, so that they have no location; see `KeyframeScanner.isMissing`.
    static func splitsFrames(_ track: AVAssetTrack) -> Bool {
        guard let sample = track.makeSampleCursorAtFirstSampleInDecodeOrder() else { return false }
        return sample.currentSampleStorageRange.offset < 0
    }

    /// Where a video track of a stream has pictures. The system counts it from the start, even if the sound starts
    /// earlier.
    static func shownRange(of track: AVAssetTrack, in asset: AVAsset) async throws -> CMTimeRange {
        let source = try await FrameStepper.Source(track, duration: asset.load(.duration))
        let range = try await track.load(.timeRange)
        let start = try await BlockingIO.run { _ in source.frames().firstFrame } ?? range.start
        return range.intersection(CMTimeRange(start: start, end: max(start, range.end)))
    }

    /// After damage, the system sometimes stops reading a stream early, without an error. The last picture then
    /// stands still until the end. Returns when that starts in each of these ranges of `asset` it happened to,
    /// if they were exported to `output` one after another. Other files don't have the problem.
    static func lostPictures(in output: AVAsset, ranges: [CMTimeRange], of asset: AVAsset) async throws -> [CMTime] {
        var tracks: [(track: AVAssetTrack, parts: [CMTimeRange?])] = []
        for track in try await asset.loadTracks(withMediaType: .video) {
            guard try await isStream(track) else { return [] }
            let shown = try await shownRange(of: track, in: asset)
            tracks.append((track, ranges.map { range in
                let part = range.intersection(shown)
                return part.duration.seconds > Exporter.longestIgnoredGap ? part : nil
            }))
        }
        let exported = try await output.loadTracks(withMediaType: .video)
        // The export may leave out those that are hardly shown.
        if exported.count != tracks.count { tracks = tracks.filter { $0.parts.contains { $0 != nil } } }
        /// Of those in all tracks, the first in each range.
        func first(_ times: [[CMTime?]]) -> [CMTime] {
            ranges.indices.compactMap { i in times.compactMap { $0[i] }.min() }
        }
        // It isn't clear which one is missing.
        if exported.count < tracks.count { return first(tracks.map { $0.parts.map { $0?.start } }) }
        guard exported.count == tracks.count else { return [] }

        var lost: [[CMTime?]] = []
        for (exportedTrack, (track, parts)) in zip(exported, tracks) {
            let source = try await FrameStepper.Source(track, duration: asset.load(.duration))
            let saved = try await FrameStepper.Source(exportedTrack, duration: output.load(.duration))
            lost.append(try await BlockingIO.run { isCancelled in
                lostPictures(in: saved.frames(), ranges: ranges, parts: parts, of: source.frames(),
                             isCancelled: isCancelled)
            })
        }
        return first(lost)
    }

    /// `parts` are those of `ranges` that have pictures.
    private static func lostPictures(in saved: FrameStepper, ranges: [CMTimeRange], parts: [CMTimeRange?],
                                     of original: FrameStepper, isCancelled: () -> Bool) -> [CMTime?] {
        var offset = CMTime.zero
        return zip(ranges, parts).map { range, part in
            defer { offset = offset + range.duration }
            // The sound can go on after the video.
            guard let end = part?.end, !isCancelled() else { return nil }
            // The exported video may also end before its sound.
            let time = saved.timeWithFrame(near: offset + (end - range.start) - KeyframeScanner.roundingGap)
            let lastSaved = saved.frameRange(at: time).start
            let lastShown = range.start + max(.zero, lastSaved - offset)
            let next = original.frameRange(at: lastShown + KeyframeScanner.roundingGap).end
            return (end - next).seconds > Exporter.longestIgnoredGap ? next : nil
        }
    }

    /// Call this before anything else reads the asset. The system estimates the data rate from what was read so far,
    /// and then keeps to that. Otherwise the same stream could look like another one.
    static func rememberContents(of asset: AVURLAsset) async {
        _ = try? await contents(of: asset)
    }

    private struct Content: Equatable {
        var id: CMPersistentTrackID
        var type: AVMediaType
        var range: CMTimeRange
        /// Tells apart videos of the same length. The system doesn't know the size of the frames in a stream.
        /// The bits, as a number that isn't known would differ from itself.
        var dataRate: UInt32
    }

    private static func contents(of asset: AVURLAsset) async throws -> [Content] {
        var contents: [Content] = []
        for track in try await asset.load(.tracks) where [.video, .audio].contains(track.mediaType) {
            let (range, dataRate) = try await track.load(.timeRange, .estimatedDataRate)
            contents.append(Content(id: track.trackID, type: track.mediaType, range: range,
                                    dataRate: dataRate.bitPattern))
        }
        return contents
    }
}
