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
    /// The file ends before some of its frames.
    struct IncompleteVideo: Error {
        /// The parts whose frames or sound are missing, in order, on the asset's timeline.
        let missing: [CMTimeRange]
    }

    /// Runs off the main actor. Cancelling it doesn't wait for a volume that doesn't respond.
    static func scan(asset: AVAsset, track: AVAssetTrack) async throws -> [CMTime] {
        let edits = try await edits(of: track)
        var sound: [(track: AVAssetTrack, edits: [CMTimeMapping])] = []
        for track in try await asset.loadTracks(withMediaType: .audio) {
            sound.append((track, try await self.edits(of: track)))
        }
        // Not changed anymore, for the closure.
        let soundTracks = sound
        return try await BlockingIO.run { isCancelled in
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
            // The reader often stops at missing frames without an error, but only marks the real end with
            // `permanentEmptyMedia`, and never in some formats, such as AVI. With several edits, the times
            // can't tell: an earlier one, or its hidden frames, may reach the last frame.
            var isComplete = false
            var lastRead = CMTime.negativeInfinity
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
            if reader.status == .failed || !isComplete {
                let (isAtEnd, missing) = try missingFrames(of: track, after: edits.count <= 1 ? lastRead : nil)
                if !missing.isEmpty {
                    // Only the frames tell whether the video is incomplete, but its sound may end earlier.
                    let missingSound = soundTracks.flatMap { sound in
                        shown(((try? missingFrames(of: sound.track, after: nil))?.missing ?? []), edits: sound.edits)
                    }
                    throw IncompleteVideo(missing: merged(shown(missing, edits: edits) + missingSound))
                }
                if reader.status == .failed || !isAtEnd { throw reader.error ?? CocoaError(.fileReadUnknown) }
            }
            guard hasKeyframes else { throw CocoaError(.fileReadCorruptFile) }
            return times.sorted()
        }
    }

    private static func edits(of track: AVAssetTrack) async throws -> [CMTimeMapping] {
        try await track.load(.segments).filter { !$0.isEmpty }.map(\.timeMapping)
    }

    /// Whether `lastRead` is known to be the last frame, and which of those after it, or of all if it's
    /// nil, the file ends before. There may be none: the reader may also have stopped because the file
    /// couldn't be read for a moment, or at all, as when its disk was disconnected.
    private static func missingFrames(of track: AVAssetTrack,
                                      after lastRead: CMTime?) throws -> (isAtEnd: Bool, missing: [CMTimeRange]) {
        guard let frame = track.makeSampleCursorAtLastSampleInDecodeOrder() else { return (false, []) }
        let end = frame.decodeTimeStamp
        // The frames of a MOV file can be in another file.
        let storage = frame.currentChunkStorageURL
        guard let url = storage ?? (track.asset as? AVURLAsset)?.url else { return (false, []) }
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        let fileSize = try file.seekToEnd()
        var missing: [CMTimeRange] = []
        // Usually these are the last ones, but frames can be stored in another order.
        repeat {
            if frame.currentChunkStorageURL == storage, isMissing(frame.currentSampleStorageRange, fileSize: fileSize) {
                missing.append(CMTimeRange(start: frame.presentationTimeStamp, duration: frame.currentSampleDuration))
            }
        } while frame.decodeTimeStamp > lastRead ?? .negativeInfinity && frame.stepInDecodeOrder(byCount: -1) == -1
        return (lastRead == end, missing)
    }

    /// Where the edits show these parts of a track.
    static func shown(_ ranges: [CMTimeRange], edits: [CMTimeMapping]) -> [CMTimeRange] {
        merged(ranges).flatMap { range in
            edits.compactMap { edit in
                let part = range.intersection(edit.source)
                guard !part.isEmpty else { return nil }
                func time(_ time: CMTime) -> CMTime {
                    CMTimeMapTimeFromRangeToRange(time, fromRange: edit.source, toRange: edit.target)
                }
                return CMTimeRange(start: time(part.start), end: time(part.end))
            }
        }
    }

    /// Joins ranges that overlap, touch or almost do. If frames are stored in another order than
    /// they're shown in, single ones between missing ones may be there, but are of no use.
    static func merged(_ ranges: [CMTimeRange]) -> [CMTimeRange] {
        let gap = CMTime(value: 1, timescale: 2)
        return ranges.sorted { $0.start < $1.start }.reduce(into: []) { merged, range in
            if let last = merged.last, range.start <= last.end + gap {
                merged[merged.count - 1] = CMTimeRange(start: last.start, end: max(last.end, range.end))
            } else {
                merged.append(range)
            }
        }
    }

    /// Whether the file ends before a frame that should be at `location`. A damaged file can give any
    /// numbers. The offset is -1 in formats that split frames up, such as MPEG transport streams.
    static func isMissing(_ location: AVSampleCursorStorageRange, fileSize: UInt64) -> Bool {
        guard location.offset >= 0, location.length >= 0 else { return false }
        let (end, overflow) = UInt64(location.offset).addingReportingOverflow(UInt64(location.length))
        return overflow || end > fileSize
    }
}
