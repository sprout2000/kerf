import AVFoundation

/// Finds the presentation times of all sync samples (keyframes) in a video track
/// by reading the compressed samples without decoding them.
///
/// Finds none if an edit list hides them all, as in a short precise cut. Fails if there are none
/// at all, or if frames are missing from the end of a MOV or MP4 file, as after a download that
/// stopped early. In other formats, that isn't noticed.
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
            // `permanentEmptyMedia`, and not in all formats: see `marksEnd`. The times can't tell:
            // hidden frames may reach the end early.
            var isComplete = false
            while let sample = output.copyNextSampleBuffer() {
                if isCancelled() {
                    // Not from another thread: that isn't allowed during `copyNextSampleBuffer`.
                    reader.cancelReading()
                    throw CancellationError()
                }
                if sample.attachments[.permanentEmptyMedia] != nil { isComplete = true }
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
            if !isComplete, try marksEnd(of: asset) { throw IncompleteVideo() }
            guard hasKeyframes else { throw CocoaError(.fileReadCorruptFile) }
            return times.sorted()
        }
    }

    /// Whether the reader marks the real end of videos in this format: MOV and MP4, but not AVI.
    /// Throws if the file can't be read, as when its disk was disconnected.
    private static func marksEnd(of asset: AVAsset) throws -> Bool {
        guard let url = (asset as? AVURLAsset)?.url else { return false }
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        guard let start = try file.read(upToCount: 8), !start.isEmpty else { throw CocoaError(.fileReadUnknown) }
        // MOV and MP4 files start with the length and type of their first part.
        let type = String(decoding: start.dropFirst(4), as: UTF8.self)
        return ["ftyp", "moov", "mdat", "wide", "free", "skip"].contains(type)
    }
}
