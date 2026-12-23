import AVFoundation

/// Finds the presentation times of all sync samples (keyframes) in a video track
/// by reading the compressed samples without decoding them.
///
/// Times are on the asset's timeline, with edit lists applied, and are kept as `CMTime`:
/// rounding one to just before its keyframe would pull the previous GOP into an export.
enum KeyframeScanner {
    /// Nonisolated async, so it runs off the main actor and is cancelled with its caller.
    static func scan(asset: AVAsset, track: AVAssetTrack) async throws -> [CMTime] {
        do {
            let reader = try AVAssetReader(asset: asset)
            let output = AVAssetReaderTrackOutput(track: track, outputSettings: nil)
            output.alwaysCopiesSampleData = false
            guard reader.canAdd(output) else { return [] }
            reader.add(output)
            guard reader.startReading() else {
                throw reader.error ?? CocoaError(.fileReadUnknown)
            }

            var times: [CMTime] = []
            while let sample = output.copyNextSampleBuffer() {
                if Task.isCancelled {
                    reader.cancelReading()
                    throw CancellationError()
                }
                guard CMSampleBufferGetNumSamples(sample) > 0 else { continue }

                var isSync = true
                var isHidden = false
                if let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false) as? [[String: Any]],
                   let first = attachments.first {
                    isSync = !(first[kCMSampleAttachmentKey_NotSync as String] as? Bool ?? false)
                    // Only decoded to reach later frames; an edit list hides it.
                    isHidden = first[kCMSampleAttachmentKey_DoNotDisplay as String] as? Bool ?? false
                }
                if isSync, !isHidden {
                    let t = CMSampleBufferGetOutputPresentationTimeStamp(sample)
                    if t.isNumeric { times.append(t) }
                }
            }
            if reader.status == .failed, let error = reader.error { throw error }
            return times.sorted()
        }
    }
}
