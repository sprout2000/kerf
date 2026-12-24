import AVFoundation

/// Finds the presentation times of all sync samples (keyframes) in a video track
/// by reading the compressed samples without decoding them.
///
/// Finds none if an edit list hides them all, as in a short precise cut. Fails if there are none
/// at all: the reader doesn't report frames that are missing from the file.
///
/// Times are on the asset's timeline, with edit lists applied, and are kept as `CMTime`:
/// rounding one to just before its keyframe would pull the previous GOP into an export.
enum KeyframeScanner {
    /// Runs off the main actor. Cancelling it doesn't wait for a volume that doesn't respond.
    static func scan(asset: AVAsset, track: AVAssetTrack) async throws -> [CMTime] {
        try await BlockingRead.run { isCancelled in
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
            while let sample = output.copyNextSampleBuffer() {
                if isCancelled() {
                    // Not from another thread: that isn't allowed during `copyNextSampleBuffer`.
                    reader.cancelReading()
                    throw CancellationError()
                }
                guard CMSampleBufferGetNumSamples(sample) > 0 else { continue }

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
            guard hasKeyframes else { throw CocoaError(.fileReadCorruptFile) }
            return times.sorted()
        }
    }
}
