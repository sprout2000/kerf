import AVFoundation

/// Finds the presentation times of all sync samples (keyframes) in a video track
/// by reading the compressed samples without decoding them.
enum KeyframeScanner {
    /// Nonisolated async, so it runs off the main actor and is cancelled with its caller.
    static func scan(asset: AVAsset, track: AVAssetTrack) async throws -> [Double] {
        do {
            let reader = try AVAssetReader(asset: asset)
            let output = AVAssetReaderTrackOutput(track: track, outputSettings: nil)
            output.alwaysCopiesSampleData = false
            guard reader.canAdd(output) else { return [] }
            reader.add(output)
            guard reader.startReading() else {
                throw reader.error ?? CocoaError(.fileReadUnknown)
            }

            var times: [Double] = []
            while let sample = output.copyNextSampleBuffer() {
                if Task.isCancelled {
                    reader.cancelReading()
                    throw CancellationError()
                }
                guard CMSampleBufferGetNumSamples(sample) > 0 else { continue }

                var isSync = true
                if let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false) as? [[String: Any]],
                   let first = attachments.first,
                   let notSync = first[kCMSampleAttachmentKey_NotSync as String] as? Bool {
                    isSync = !notSync
                }
                if isSync {
                    let t = CMSampleBufferGetPresentationTimeStamp(sample).seconds
                    if t.isFinite { times.append(t) }
                }
            }
            if reader.status == .failed, let error = reader.error { throw error }
            return times.sorted()
        }
    }
}
