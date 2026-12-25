import AVFoundation

/// Finds the presentation times of all sync samples (keyframes) in a video track
/// by reading the compressed samples without decoding them.
///
/// Finds none if an edit list hides them all, as in a short precise cut. Fails if there are none
/// at all, or if the file ends before some of its frames or sound, as after a download that stopped early.
///
/// Times are on the asset's timeline, with edit lists applied, and are kept as `CMTime`:
/// rounding one to just before its keyframe would pull the previous GOP into an export.
enum KeyframeScanner {
    struct Result {
        var keyframes: [CMTime]
        /// The parts that are in the file, but need frames that are clearly damaged, in order, on the
        /// asset's timeline. They can be exported, but can't be played properly. In an incomplete video,
        /// only those before the first missing frame.
        var damaged: [CMTimeRange] = []
    }

    /// The file ends before some of its frames or sound.
    struct IncompleteVideo: Error {
        /// The parts that can't be exported, as frames, sound or other data are missing, in order, on
        /// the asset's timeline. Timecode and chapters don't count if an export to MP4 can leave them out.
        let missing: [CMTimeRange]
        /// What was found in the rest, as `scan` returns it.
        let found: Result
    }

    /// Runs off the main actor. Cancelling it doesn't wait for a volume that doesn't respond.
    static func scan(asset: AVAsset, track: AVAssetTrack) async throws -> Result {
        let edits = try await edits(of: track)
        // Right away: if the disk is renamed during the scan, the file isn't at its URL anymore.
        var file = SourceFile(of: asset)
        file.earlierSize = try? await BlockingIO.run { [file] _ in try file.size(of: nil) }
        // These are exported too, and may be incomplete even if all frames are there.
        async let missingInOthers = missingParts(of: asset, except: track, file: file)
        let found = try await scan(asset: asset, track: track, edits: edits, file: file)
        let others = await missingInOthers
        try Task.checkCancellation()
        // Timecode and chapters are left out of some exports, such as to MP4. If only those are missing,
        // everything can still be exported that way.
        let optional = others.isEmpty ? [] : ((try? await timecodeAndChapters(of: asset)) ?? []).map(\.trackID)
        var missing = found.missing + others.filter { !optional.contains($0.track) }.flatMap(\.parts)
        guard !missing.isEmpty else { return found.result }
        // Without MP4, only merges with gaps leave out timecode, so single segments can't be exported there.
        if !others.isEmpty, await !Exporter.fitsMP4(asset) { missing = found.missing + others.flatMap(\.parts) }
        throw IncompleteVideo(missing: merged(missing), found: found.result)
    }

    /// Timecode tracks, and those with chapters. Other text tracks, such as subtitles, aren't left out of MP4 files.
    private static func timecodeAndChapters(of asset: AVAsset) async throws -> [AVAssetTrack] {
        let tracks = try await asset.load(.tracks)
        var chapters: Set<CMPersistentTrackID> = []
        for track in tracks where try await track.load(.availableTrackAssociationTypes).contains(.chapterList) {
            chapters.formUnion(try await track.loadAssociatedTracks(ofType: .chapterList).map(\.trackID))
        }
        return tracks.filter {
            $0.mediaType == .timecode || $0.mediaType == .text && chapters.contains($0.trackID)
        }
    }

    /// Whether the file ends before timecode or chapters in these ranges, but has all their frames,
    /// sound and other data. Missing timecode doesn't count unless the export `includesTimecode`.
    /// `source` is where the file is now, if that may have changed since the asset was loaded.
    static func missesOnlyTimecodeOrChapters(_ asset: AVAsset, source: URL? = nil, in ranges: [CMTimeRange],
                                             includesTimecode: Bool) async throws -> Bool {
        let file = SourceFile(of: asset, at: source)
        func isIncomplete(_ track: AVAssetTrack) async throws -> Bool {
            try await missingParts(of: track, file: file).contains { part in
                ranges.contains { !$0.intersection(part).isEmpty }
            }
        }
        let timecodeAndChapters = try await timecodeAndChapters(of: asset)
        // These first: they have few samples, while going through all frames can take a while.
        var missesAny = false
        for track in timecodeAndChapters where !missesAny && (includesTimecode || track.mediaType != .timecode) {
            missesAny = try await isIncomplete(track)
        }
        guard missesAny else { return false }
        let ids = timecodeAndChapters.map(\.trackID)
        for track in try await asset.load(.tracks) where !ids.contains(track.trackID) {
            if try await isIncomplete(track) { return false }
        }
        return true
    }

    /// What the file ends before in each of the other tracks that miss something, as far as they can be read.
    private static func missingParts(of asset: AVAsset, except track: AVAssetTrack, file: SourceFile)
        async -> [(track: CMPersistentTrackID, parts: [CMTimeRange])] {
        var missing: [(track: CMPersistentTrackID, parts: [CMTimeRange])] = []
        for other in (try? await asset.load(.tracks)) ?? [] where other.trackID != track.trackID {
            guard let parts = try? await missingParts(of: other, file: file), !parts.isEmpty else { continue }
            missing.append((other.trackID, parts))
        }
        return missing
    }

    /// What was found in the frames that are there, and the parts that need missing ones.
    private static func scan(asset: AVAsset, track: AVAssetTrack, edits: [CMTimeMapping], file: SourceFile)
        async throws -> (result: Result, missing: [CMTimeRange]) {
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
            var damage = Damage()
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
                damage.add(sample)
                // Only decoded to reach later frames; an edit list hides it.
                let isHidden = attachments?[.doNotDisplay] as? Bool ?? false
                if isSync, !isHidden {
                    let t = sample.outputPresentationTimeStamp
                    if t.isNumeric { times.append(t) }
                }
            }
            let damaged = shown(damage.parts, edits: edits)
            if reader.status == .failed || !isComplete {
                let (isAtEnd, missing, keyframes) = try missingFrames(
                    of: track, after: edits.count <= 1 ? lastRead : .negativeInfinity, file: file,
                    isCancelled: isCancelled)
                if !missing.isEmpty {
                    // Not those read above: there can be more after the missing frames.
                    return (Result(keyframes: keyframes.flatMap { shown($0, edits: edits) }.sorted(),
                                   damaged: damaged),
                            shown(missing, edits: edits))
                }
                if reader.status == .failed || !isAtEnd { throw reader.error ?? CocoaError(.fileReadUnknown) }
            }
            guard hasKeyframes else { throw CocoaError(.fileReadCorruptFile) }
            return (Result(keyframes: times.sorted(), damaged: damaged), [])
        }
    }

    /// Collects the parts of a track that need damaged frames, from its frames in decoding order.
    struct Damage {
        private(set) var parts: [CMTimeRange] = []
        /// A frame since the last keyframe is damaged. The later ones build on it.
        private var isOngoing = false
        /// The start of the frame that ended the damage. Frames shown before it can still build on the
        /// damaged ones.
        private var end: CMTime?

        mutating func add(_ sample: CMSampleBuffer) {
            let start = sample.presentationTimeStamp
            let attachments = sample.sampleAttachments.first
            // Decoding can also start at a partial sync frame, but not show all frames after it.
            let isSync = !(attachments?[.notSync] as? Bool ?? false)
                || attachments?[.partialSync] as? Bool ?? false
            // Until the next keyframe, it makes no difference whether more are damaged.
            if isSync || !isOngoing, FrameChecker.isDamaged(sample) {
                isOngoing = true
            } else if isSync {
                end = isOngoing ? start : nil
                isOngoing = false
            }
            guard isOngoing || end.map({ start < $0 }) == true else { return }
            KeyframeScanner.add(CMTimeRange(start: start, duration: sample.duration), to: &parts)
        }
    }

    private static func edits(of track: AVAssetTrack) async throws -> [CMTimeMapping] {
        try await track.load(.segments).filter { !$0.isEmpty }.map(\.timeMapping)
    }

    /// Whether `lastRead` is known to be the last frame, and which parts after it need frames that the
    /// file ends before. Those go on until the next keyframe, as the frames up to it build on them.
    /// If any are missing, `keyframes` are all that are there.
    /// There may be none: the reader may also have stopped because the file couldn't be read for a
    /// moment, or at all, as when its disk was disconnected.
    private static func missingFrames(of track: AVAssetTrack, after lastRead: CMTime, file: SourceFile,
                                      isCancelled: () -> Bool)
        throws -> (isAtEnd: Bool, missing: [CMTimeRange], keyframes: [CMTimeRange]) {
        guard let frame = track.makeSampleCursorAtLastSampleInDecodeOrder() else { return (false, [], []) }
        let end = frame.decodeTimeStamp
        // The frames of a MOV file can be in another file.
        let storage = frame.currentChunkStorageURL
        guard let fileSize = try file.size(of: storage) else { return (false, [], []) }
        var missing: [CMTimeRange] = []
        var keyframes: [CMTimeRange] = []
        // The frames that are there, back from the next keyframe, or from the end.
        var dependent: CMTimeRange?
        // Usually the missing ones are the last ones, but frames can be stored in another order.
        repeat {
            if isCancelled() { throw CancellationError() }
            let shown = CMTimeRange(start: frame.presentationTimeStamp, duration: frame.currentSampleDuration)
            if frame.currentChunkStorageURL == storage, isMissing(frame.currentSampleStorageRange, fileSize: fileSize) {
                add(dependent?.union(shown) ?? shown, to: &missing)
                dependent = nil
            } else if frame.currentSampleSyncInfo.sampleIsFullSync.boolValue {
                keyframes.append(shown)
                // Only frames shown before the keyframe can build on those before it.
                dependent = dependent.flatMap {
                    $0.start < shown.start ? CMTimeRange(start: $0.start, end: shown.start) : nil
                }
            } else {
                dependent = dependent?.union(shown) ?? shown
            }
        } while (frame.decodeTimeStamp > lastRead || !missing.isEmpty) && frame.stepInDecodeOrder(byCount: -1) == -1
        return (lastRead == end, missing, keyframes)
    }

    /// The parts of a track that the file ends before, on the asset's timeline.
    private static func missingParts(of track: AVAssetTrack, file: SourceFile) async throws -> [CMTimeRange] {
        let edits = try await edits(of: track)
        return try await BlockingIO.run { isCancelled in
            guard let sample = track.makeSampleCursorAtLastSampleInDecodeOrder(),
                  // Some formats don't tell; see `isMissing`. Going through all samples would take seconds.
                  sample.currentChunkStorageRange.offset >= 0 else { return [] }
            if track.mediaType == .video {
                let frames = try missingFrames(of: track, after: .negativeInfinity, file: file,
                                               isCancelled: isCancelled)
                return shown(frames.missing, edits: edits)
            }
            let storage = sample.currentChunkStorageURL
            guard let fileSize = try file.size(of: storage) else { return [] }
            var missing: [CMTimeRange] = []
            repeat {
                if isCancelled() { throw CancellationError() }
                guard sample.currentChunkStorageURL == storage else { continue }
                // Uncompressed sound has tens of thousands of samples per second, so one by one only in
                // the chunk that the file ends in.
                let chunk = sample.currentChunkStorageRange
                let before = max(0, sample.currentSampleIndexInChunk)
                var end = sample.presentationTimeStamp + sample.currentSampleDuration
                // Compressed sound also needs the packet before it.
                if track.mediaType == .audio { end = end + sample.currentSampleDuration }
                if !isMissing(chunk, fileSize: fileSize) {
                    _ = sample.stepInDecodeOrder(byCount: -before)
                } else if chunk.offset >= fileSize {
                    _ = sample.stepInDecodeOrder(byCount: -before)
                    add(CMTimeRange(start: sample.presentationTimeStamp, end: end), to: &missing)
                } else if isMissing(sample.currentSampleStorageRange, fileSize: fileSize) {
                    add(CMTimeRange(start: sample.presentationTimeStamp, end: end), to: &missing)
                }
            } while sample.stepInDecodeOrder(byCount: -1) == -1
            return shown(missing, edits: edits)
        }
    }

    /// The asset's own file. It may not stay at its URL: the asset doesn't notice if the disk is renamed.
    private struct SourceFile {
        /// As the asset and its samples have it.
        private let url: URL?
        /// Where the file is now, as far as that's known.
        private let location: URL?
        /// Used if the file isn't there anymore. Otherwise it may be out of date, as during a download.
        var earlierSize: UInt64?

        init(of asset: AVAsset, at source: URL? = nil) {
            url = (asset as? AVURLAsset)?.url
            location = source ?? url
        }

        /// The size of the file with these samples, which can be another one.
        func size(of storage: URL?) throws -> UInt64? {
            if let storage, storage.path != url?.path { return try KeyframeScanner.size(of: storage) }
            guard let location else { return nil }
            do {
                return try KeyframeScanner.size(of: location)
            } catch {
                guard let earlierSize else { throw error }
                return earlierSize
            }
        }
    }

    private static func size(of file: URL) throws -> UInt64 {
        let file = try FileHandle(forReadingFrom: file)
        defer { try? file.close() }
        return try file.seekToEnd()
    }

    /// Extends the last range if `range` touches it, as there can be millions of samples.
    private static func add(_ range: CMTimeRange, to ranges: inout [CMTimeRange]) {
        if let last = ranges.last, range.start <= last.end, last.start <= range.end {
            ranges[ranges.count - 1] = last.union(range)
        } else {
            ranges.append(range)
        }
    }

    /// When the edits start to show a frame of a track. They may show only the end of it.
    private static func shown(_ frame: CMTimeRange, edits: [CMTimeMapping]) -> [CMTime] {
        shown([frame], edits: edits).map(\.start)
    }

    /// Where the edits show these parts of a track.
    static func shown(_ ranges: [CMTimeRange], edits: [CMTimeMapping]) -> [CMTimeRange] {
        // If frames are stored in another order than they're shown in, single ones between missing ones
        // may be there, but are of no use.
        merged(ranges, across: CMTime(value: 1, timescale: 2)).flatMap { range in
            edits.compactMap { edit in
                // A single frame that stays on screen.
                if edit.source.duration == .zero {
                    return range.containsTime(edit.source.start) ? edit.target : nil
                }
                let part = range.intersection(edit.source)
                guard !part.isEmpty else { return nil }
                func time(_ time: CMTime) -> CMTime {
                    CMTimeMapTimeFromRangeToRange(time, fromRange: edit.source, toRange: edit.target)
                }
                return CMTimeRange(start: time(part.start), end: time(part.end))
            }
        }
    }

    /// Joins ranges that overlap, or are at most `gap` apart: by default, only by rounding.
    static func merged(_ ranges: [CMTimeRange],
                       across gap: CMTime = CMTime(value: 1, timescale: 1000)) -> [CMTimeRange] {
        ranges.sorted { $0.start < $1.start }.reduce(into: []) { merged, range in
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
