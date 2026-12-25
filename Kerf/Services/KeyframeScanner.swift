import AVFoundation

/// Finds the presentation times of all sync samples (keyframes) in a video track
/// by reading the compressed samples without decoding them.
///
/// Finds none if an edit list hides them all, as in a short precise cut. Fails if there are none
/// at all, or if frames are missing from the end of the file, as after a download that stopped early.
///
/// Times are on the asset's timeline, with edit lists applied, and are kept as `CMTime`:
/// rounding one to just before its keyframe would pull the previous GOP into an export.
enum KeyframeScanner {
    /// Frames are missing from the end of the file.
    struct IncompleteVideo: Error {}

    /// Runs off the main actor. Cancelling it doesn't wait for a volume that doesn't respond.
    static func scan(asset: AVAsset, track: AVAssetTrack) async throws -> [CMTime] {
        try await BlockingIO.run { isCancelled in
            let reader = try AVAssetReader(asset: asset)
            let output = AVAssetReaderTrackOutput(track: track, outputSettings: nil)
            output.alwaysCopiesSampleData = false
            guard reader.canAdd(output) else { throw CocoaError(.fileReadUnknown) }
            reader.add(output)
            guard reader.startReading() else {
                throw reader.error ?? CocoaError(.fileReadUnknown)
            }

            var times: [CMTime] = []
            var hasKeyframes = false
            // The reader stops at missing frames without an error, but only marks the real end with
            // `permanentEmptyMedia`, and never in AVI files. The times can't tell: hidden frames may
            // reach the end early.
            var isComplete = false
            var lastRead = CMTime.invalid
            while let sample = output.copyNextSampleBuffer() {
                if isCancelled() {
                    // Not from another thread: that isn't allowed during `copyNextSampleBuffer`.
                    reader.cancelReading()
                    throw CancellationError()
                }
                if sample.attachments[.permanentEmptyMedia] != nil { isComplete = true }
                guard CMSampleBufferGetNumSamples(sample) > 0 else { continue }
                lastRead = sample.decodeTimeStamp.isValid ? sample.decodeTimeStamp : sample.presentationTimeStamp

                let attachments = sample.sampleAttachments.first
                let isSync = !(attachments?[.notSync] as? Bool ?? false)
                if isSync { hasKeyframes = true }
                // Only decoded to reach later frames; an edit list hides it.
                let isHidden = attachments?[.doNotDisplay] as? Bool ?? false
                if isSync, !isHidden {
                    let t = sample.outputPresentationTimeStamp
                    if t.isNumeric { times.append(t) }
                }
            }
            if reader.status == .failed, let error = reader.error { throw error }
            if !isComplete { try checkEnd(of: track, lastRead: lastRead) }
            guard hasKeyframes else { throw CocoaError(.fileReadCorruptFile) }
            return times.sorted()
        }
    }

    /// Throws unless `lastRead` is the last frame that the file should have. It's only called
    /// incomplete if the file ends before that one: the reader may also have stopped because the
    /// file couldn't be read for a moment, or at all, as when its disk was disconnected.
    private static func checkEnd(of track: AVAssetTrack, lastRead: CMTime) throws {
        // Without a list of its frames, there's no telling.
        guard let last = track.makeSampleCursorAtLastSampleInDecodeOrder() else { return }
        // The frames of a MOV file can be in another file.
        guard let url = last.currentChunkStorageURL ?? (track.asset as? AVURLAsset)?.url else { return }
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        let location = last.currentSampleStorageRange
        if try file.seekToEnd() < UInt64(location.offset + location.length) { throw IncompleteVideo() }
        guard lastRead == last.decodeTimeStamp else { throw CocoaError(.fileReadUnknown) }
    }
}
