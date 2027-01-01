@preconcurrency import AVFoundation

/// Finds the presentation times of all sync samples (keyframes) in a video track
/// by reading the compressed samples without decoding them. Partial sync samples count too: some
/// videos have only one other keyframe, at their start.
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
        /// Those of the keyframes that frames shown before them are stored after, in H.264. If an export starts
        /// before or at one, but not at another keyframe, macOS shows hardly any picture from it.
        var openKeyframes: [CMTime] = []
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
        // Right away: if the disk is renamed or the file replaced during the scan, it isn't at its URL anymore.
        let file = try await BlockingIO.run { _ in SourceFile(of: asset, staysOpen: true) }
        // These are exported too, and may be incomplete even if all frames are there.
        async let missingInOthers = missingParts(of: asset, except: track, file: file)
        let toRead = try await trackToRead(track, of: asset)
        let found = try await scan(asset: toRead.asset, track: toRead.track, edits: edits, file: file)
        // The rest of the file may have arrived meanwhile, as at the end of a download.
        let others = await stillMissing(await missingInOthers, file: file)
        try Task.checkCancellation()
        // Timecode and chapters are left out of some exports, such as to MP4. If only those are missing,
        // everything can still be exported that way.
        let optional = others.isEmpty ? [] : (try? await timecodeAndChapters(of: asset)) ?? []
        let fitsMP4 = others.isEmpty ? true : await Exporter.fitsMP4(asset)
        // Otherwise only merges with gaps leave out timecode, and nothing leaves out chapters.
        let optionalIDs = optional.filter { fitsMP4 || $0.mediaType == .timecode }.map(\.trackID)
        let needed = others.filter { !optionalIDs.contains($0.track.trackID) }
        guard !found.missing.isEmpty || !needed.isEmpty else { return found.result }
        // Single segments can't be exported without the timecode if the video doesn't fit MP4.
        let missing = found.missing + (fitsMP4 ? needed : others).flatMap(\.parts)
        throw IncompleteVideo(missing: merged(missing), found: found.result)
    }

    /// Timecode tracks, and those with chapters. Other text tracks, such as subtitles, aren't left out of MP4 files.
    private static func timecodeAndChapters(of asset: AVAsset) async throws -> [AVAssetTrack] {
        let chapters = try await Exporter.chapterTrackIDs(of: asset)
        return try await asset.load(.tracks).filter {
            $0.mediaType == .timecode || $0.mediaType == .text && chapters.contains($0.trackID)
        }
    }

    /// Which of timecode and chapters, as `.timecode` and `.text`, the file ends before in these ranges. Nil if
    /// frames, sound or other data are missing, too. Timecode doesn't count unless the export `includesTimecode`.
    /// `source` is where the file is now, if that may have changed since the asset was loaded.
    static func missingTimecodeOrChapters(_ asset: AVAsset, source: URL? = nil, in ranges: [CMTimeRange],
                                          includesTimecode: Bool) async throws -> Set<AVMediaType>? {
        let file = SourceFile(of: asset, at: source)
        func isIncomplete(_ track: AVAssetTrack) async throws -> Bool {
            try await missingParts(of: track, file: file).contains { part in
                ranges.contains { !$0.intersection(part).isEmpty }
            }
        }
        let timecodeAndChapters = try await timecodeAndChapters(of: asset)
        // These first: they have few samples, while going through all frames can take a while.
        var missing: Set<AVMediaType> = []
        for track in timecodeAndChapters where includesTimecode || track.mediaType != .timecode {
            if try await isIncomplete(track) { missing.insert(track.mediaType) }
        }
        guard !missing.isEmpty else { return [] }
        let ids = timecodeAndChapters.map(\.trackID)
        for track in try await asset.load(.tracks) where !ids.contains(track.trackID) {
            if try await isIncomplete(track) { return nil }
        }
        return missing
    }

    private typealias MissingParts = [(track: AVAssetTrack, parts: [CMTimeRange])]

    /// What the file ends before in each of the other tracks that miss something, as far as they can be read.
    private static func missingParts(of asset: AVAsset, except track: AVAssetTrack, file: SourceFile)
        async -> MissingParts {
        var missing: MissingParts = []
        for other in (try? await asset.load(.tracks)) ?? [] where other.trackID != track.trackID {
            guard let parts = try? await missingParts(of: other, file: file), !parts.isEmpty else { continue }
            missing.append((other, parts))
        }
        return missing
    }

    /// These parts of other tracks as they are now. Those that can't be looked up again stay the same.
    private static func stillMissing(_ missing: MissingParts, file: SourceFile) async -> MissingParts {
        var still: MissingParts = []
        for (track, parts) in missing {
            let now = (try? await missingParts(of: track, file: file)) ?? parts
            if !now.isEmpty { still.append((track, now)) }
        }
        return still
    }

    /// The track to read all frames from, and its asset; see `TransportStream`.
    static func trackToRead(_ track: AVAssetTrack, of asset: AVAsset)
        async throws -> (asset: AVAsset, track: AVAssetTrack) {
        // Not the copy that exports use: they would lose the frame, too.
        guard let other = try await TransportStream.ownAsset(for: asset),
              let otherTrack = try await other.loadTrack(withTrackID: track.trackID) else { return (asset, track) }
        return (other, otherTrack)
    }

    /// What was found in the frames that are there, and the parts that need missing ones.
    private static func scan(asset: AVAsset, track: AVAssetTrack, edits: [CMTimeMapping], file: SourceFile)
        async throws -> (result: Result, missing: [CMTimeRange]) {
        let isStream = try await TransportStream.isStream(track)
        let isH264 = try await track.load(.formatDescriptions).contains(where: FrameChecker.isH264)
        // At the first missing frame, the reader fails and drops all frames it has read ahead, so it must stop
        // before that one. Usually, the last frame is missing, too. If not, only the reader finds out, and what is
        // before the missing part is read again. In streams, it isn't known where frames are.
        var end: CMTime?
        if !isStream {
            do {
                end = try await BlockingIO.run { isCancelled in
                    let missing = try missingFrames(of: track, after: .positiveInfinity, file: file,
                                                    isCancelled: isCancelled).missing
                    return start(of: shown(missing, across: reorderingGap, edits: edits))
                }
            } catch let error as CancellationError {
                throw error
            } catch {
                // The reader may still get to all frames.
            }
        }
        func scan(upTo end: CMTime?) async throws -> (result: Result, missing: [CMTimeRange]) {
            try await self.scan(asset: asset, track: track, edits: edits, file: file, isStream: isStream,
                                isH264: isH264, upTo: end)
        }
        var found = try await scan(upTo: end)
        // The file can grow meanwhile, as during a download, but that may take long.
        for _ in 0..<3 where start(of: found.missing) != end {
            let next = start(of: found.missing)
            do {
                found = try await scan(upTo: next)
                end = next
            } catch let error where !(error is CancellationError) && !found.missing.isEmpty {
                break
            }
        }
        if let read = end {
            if let start = start(of: found.missing) {
                // What has arrived since wasn't checked for damage.
                if read < start { found.missing.insert(CMTimeRange(start: read, end: start), at: 0) }
            } else {
                found = try await scan(upTo: nil)
            }
        }
        return found
    }

    private static func start(of ranges: [CMTimeRange]) -> CMTime? { ranges.map(\.start).min() }

    private static func scan(asset: AVAsset, track: AVAssetTrack, edits: [CMTimeMapping], file: SourceFile,
                             isStream: Bool, isH264: Bool, upTo limit: CMTime?) async throws -> (result: Result, missing: [CMTimeRange]) {
        try await BlockingIO.run { isCancelled in
            let (reader, output) = try makeReader(of: track, asset: asset)
            // A little less, as the limit may be rounded up. The last frame before it lasts longer than that.
            let readEnd = limit.map { max($0 - roundingGap, .zero) }
            if let readEnd { reader.timeRange = CMTimeRange(start: .zero, end: readEnd) }
            // An empty range can't be read.
            let canRead = readEnd.map { $0 > .zero } ?? true
            if canRead, !reader.startReading() {
                throw reader.error ?? CocoaError(.fileReadUnknown)
            }

            var times: [CMTime] = []
            var damage = Damage(isStream: isStream)
            // Only streams lose whole frames without a trace: other files list them all.
            var stream = isStream ? StreamFrames() : nil
            var hasKeyframes = false
            var open = OpenKeyframes(edits: edits)
            // The reader often stops at missing frames without an error, but only marks the real end with
            // `permanentEmptyMedia`, and never in some formats, such as AVI. With several edits, the times
            // can't tell: an earlier one, or its hidden frames, may reach the last frame.
            var isComplete = false
            var lastRead = CMTime.negativeInfinity
            var end = CMTime.negativeInfinity
            while canRead, let sample = output.copyNextSampleBuffer() {
                if isCancelled() {
                    // Not from another thread: that isn't allowed during `copyNextSampleBuffer`.
                    reader.cancelReading()
                    throw CancellationError()
                }
                if sample.attachments[.permanentEmptyMedia] != nil { isComplete = true }
                guard CMSampleBufferGetNumSamples(sample) > 0 else { continue }
                let attachments = sample.sampleAttachments.first
                let isSync = isKeyframe(attachments)
                let startsEdit = isSync && edits.count > 1 && !follows(sample, frameDecodedAt: lastRead, in: track)
                lastRead = decodeTime(of: sample)
                end = max(end, sample.presentationTimeStamp + sample.duration)
                damage.add(sample, startsEdit: startsEdit)
                stream?.add(sample, decodeTime: lastRead, isSync: isSync)
                open.add(sample, decodeTime: lastRead, isSync: isSync)
                if isSync {
                    hasKeyframes = true
                    // Only decoded to reach later frames; an edit list hides it.
                    let isHidden = attachments?[.doNotDisplay] as? Bool ?? false
                    let time = sample.outputPresentationTimeStamp
                    if !isHidden, time.isNumeric { times.append(time) }
                }
            }
            var openKeyframes = open.times
            let gap = damage.isReordered ? reorderingGap : roundingGap
            let damaged = merged(shown(damage.parts, across: gap, edits: edits)
                + shown(stream?.lostParts() ?? [], edits: edits))
            // The reader may leave out what these show, or everything if there are no others.
            let stills = edits.filter { $0.source.duration == .zero }
            if reader.status == .failed || !isComplete || limit != nil || !stills.isEmpty {
                let (isAtEnd, missing, keyframes) = try missingFrames(
                    of: track, after: edits.count <= 1 ? lastRead : .negativeInfinity, file: file,
                    isCancelled: isCancelled)
                if isH264 {
                    open.forgetKeyframe(decodedAt: lastRead)
                    // In streams, those that weren't read can't be checked, but are most likely like the others.
                    let areOpen = isStream && !openKeyframes.isEmpty
                    let others = edits.filter { $0.source.duration != .zero }
                    for keyframe in keyframes {
                        if isCancelled() { throw CancellationError() }
                        let times = shown(keyframe, edits: others).filter { !open.known.contains($0) }
                        guard !times.isEmpty,
                              areOpen || isOpenKeyframe(at: keyframe.start, of: track, asset: asset) else { continue }
                        openKeyframes += times
                    }
                }
                openKeyframes += stills.filter { isOpenKeyframe(at: $0.source.start, of: track, asset: asset) }
                    .map(\.target.start)
                if !missing.isEmpty {
                    // Not those read above: there can be more after the missing frames.
                    return (Result(keyframes: keyframes.flatMap { shown($0, edits: edits) }.sorted(),
                                   damaged: damaged, openKeyframes: openKeyframes),
                            shown(missing, across: reorderingGap, edits: edits))
                }
                // The missing frames have arrived since the limit was found.
                if limit != nil { return (Result(keyframes: []), []) }
                // After damage in a transport stream, the reader can stop early even though the file is there.
                // It does so at one of a few frames, unlike when the file can't be read for a moment.
                if reader.status == .completed, !isAtEnd, hasKeyframes, edits.count == 1, end.isNumeric,
                   isStream, file.canRead,
                   let stop = try repeatedStop(of: track, asset: asset, after: (lastRead, end), isCancelled: isCancelled) {
                    let rest = CMTimeRange(start: stop, end: max(stop, edits[0].source.end))
                    let later = keyframes.filter { $0.start >= end }.flatMap { shown($0, edits: edits) }
                    return (Result(keyframes: (times + later).sorted(),
                                   damaged: merged(damaged + shown([rest], edits: edits)),
                                   openKeyframes: openKeyframes), [])
                }
                if reader.status == .failed || !isComplete && !isAtEnd {
                    throw reader.error ?? CocoaError(.fileReadUnknown)
                }
                if !stills.isEmpty {
                    if !keyframes.isEmpty { hasKeyframes = true }
                    times += keyframes.flatMap { shown($0, edits: stills) }.filter { !times.contains($0) }
                }
            }
            guard hasKeyframes else { throw CocoaError(.fileReadCorruptFile) }
            return (Result(keyframes: times.sorted(), damaged: damaged, openKeyframes: openKeyframes), [])
        }
    }

    /// Whether the frame shown at `time` is an open keyframe: frames stored after it are shown before it.
    private static func isOpenKeyframe(at time: CMTime, of track: AVAssetTrack, asset: AVAsset) -> Bool {
        guard let frame = track.makeSampleCursor(presentationTimeStamp: time),
              isKeyframe(frame), let next = frame.copy() as? AVSampleCursor else { return false }
        // Such frames come right after it. Checked first, as this doesn't read the keyframe.
        guard next.stepInDecodeOrder(byCount: 1) == 1, !isKeyframe(next),
              next.presentationTimeStamp < frame.presentationTimeStamp,
              let sample = try? AVSampleBufferGenerator(asset: asset, timebase: nil)
                  .makeSampleBuffer(for: AVSampleBufferRequest(start: frame)) else { return false }
        return FrameChecker.isH264WithoutIDR(sample)
    }

    /// Reads the compressed frames of a track without decoding them.
    private static func makeReader(of track: AVAssetTrack, asset: AVAsset)
        throws -> (reader: AVAssetReader, output: AVAssetReaderTrackOutput) {
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: nil)
        output.alwaysCopiesSampleData = false
        guard reader.canAdd(output) else { throw CocoaError(.fileReadUnknown) }
        reader.add(output)
        return (reader, output)
    }

    private typealias Stop = (decoded: CMTime, end: CMTime)

    /// Reads the track again until the reader stops at the same frame as in one of the other reads. Returns the end of
    /// what those two got to, or nil if they all stop elsewhere.
    private static func repeatedStop(of track: AVAssetTrack, asset: AVAsset, after first: Stop,
                                     isCancelled: () -> Bool) throws -> CMTime? {
        var stops = [first]
        for _ in 0..<3 {
            guard let stop = try lastFrameRead(of: track, asset: asset, isCancelled: isCancelled) else { return nil }
            if stops.contains(where: { $0.decoded == stop.decoded }) { return stop.end }
            stops.append(stop)
        }
        return nil
    }

    /// When the last frame that a reader gets to is decoded, and the end of the frames up to there. Nil if it fails.
    private static func lastFrameRead(of track: AVAssetTrack, asset: AVAsset,
                                      isCancelled: () -> Bool) throws -> Stop? {
        let (reader, output) = try makeReader(of: track, asset: asset)
        var last: Stop = (.negativeInfinity, .negativeInfinity)
        guard reader.startReading() else { return nil }
        while let sample = output.copyNextSampleBuffer() {
            if isCancelled() {
                reader.cancelReading()
                throw CancellationError()
            }
            guard CMSampleBufferGetNumSamples(sample) > 0 else { continue }
            last = (decodeTime(of: sample), max(last.end, sample.presentationTimeStamp + sample.duration))
        }
        return reader.status == .completed && last.end.isNumeric ? last : nil
    }

    /// Whether a frame comes right after the one decoded at this time. If not, the reader went on to another edit.
    private static func follows(_ sample: CMSampleBuffer, frameDecodedAt time: CMTime, in track: AVAssetTrack) -> Bool {
        guard let frame = track.makeSampleCursor(presentationTimeStamp: sample.presentationTimeStamp),
              frame.stepInDecodeOrder(byCount: -1) == -1 else { return false }
        return CMTimeAbsoluteValue(frame.decodeTimeStamp - time) <= roundingGap
    }

    private static func decodeTime(of sample: CMSampleBuffer) -> CMTime {
        sample.decodeTimeStamp.isValid ? sample.decodeTimeStamp : sample.presentationTimeStamp
    }

    /// Decoding can also start at a partial sync frame, but not show the frames stored after it and shown before.
    private static func isKeyframe(_ attachments: CMSampleBuffer.PerSampleAttachmentsDictionary?) -> Bool {
        !(attachments?[.notSync] as? Bool ?? false) || attachments?[.partialSync] as? Bool ?? false
    }

    private static func isKeyframe(_ frame: AVSampleCursor) -> Bool {
        let info = frame.currentSampleSyncInfo
        return info.sampleIsFullSync.boolValue || info.sampleIsPartialSync.boolValue
    }

    /// Collects the parts of a track that need damaged frames, from its frames in decoding order.
    struct Damage {
        private let isStream: Bool
        private(set) var parts: [CMTimeRange] = []
        /// A frame since the last keyframe is damaged. The later ones build on it.
        private var isOngoing = false
        /// The start of the frame that ended the damage. Frames shown before it can still build on the
        /// damaged ones.
        private var end: CMTime?
        /// The start of the last keyframe.
        private var keyframe = CMTime.negativeInfinity
        /// Frames are stored in another order than they're shown in.
        private(set) var isReordered = false
        private var latestStart = CMTime.negativeInfinity
        private var lastDecoded = CMTime.negativeInfinity
        /// The last frame can have no duration. It's shown for a while anyway.
        private var lastDuration = typicalDuration

        init(isStream: Bool = false) { self.isStream = isStream }

        /// `startsEdit` is whether the reader went on to another edit with this keyframe.
        mutating func add(_ sample: CMSampleBuffer, startsEdit: Bool = false) {
            let start = sample.presentationTimeStamp
            if sample.duration != .zero { lastDuration = sample.duration }
            // Another edit can start with earlier frames, or show the same ones again.
            let decoded = decodeTime(of: sample)
            if decoded < lastDecoded { latestStart = .negativeInfinity }
            lastDecoded = decoded
            if startsEdit {
                // It doesn't build on the frames before.
                isOngoing = false
                end = nil
            }
            if start < latestStart { isReordered = true }
            latestStart = max(latestStart, start)
            let attachments = sample.sampleAttachments.first
            let isSync = isKeyframe(attachments)
            if isSync { keyframe = start }
            // Until the next keyframe, it makes no difference whether more are damaged.
            let isDamaged = (isSync || !isOngoing) && FrameChecker.isDamaged(sample, inStream: isStream)
            if isDamaged {
                // Many files say which frames no others build on.
                if isSync || attachments?[.isDependedOnByOthers] as? Bool != false {
                    // Those from the keyframe on don't build on frames shown before it.
                    if start < keyframe { end = keyframe } else { isOngoing = true }
                }
            } else if isSync {
                end = isOngoing ? start : nil
                isOngoing = false
            }
            guard isOngoing || isDamaged || end.map({ start < $0 }) == true else { return }
            KeyframeScanner.add(CMTimeRange(start: start, duration: lastDuration), to: &parts)
        }
    }

    /// Notices H.264 frames that a damaged transport stream lost altogether: the reader just goes on after them.
    struct StreamFrames {
        /// The times are in seconds, to keep them small: there can be millions. `followsLoss` is nil if it isn't known.
        private var frames: [(decoded: Double, shown: Double, isSync: Bool, followsLoss: Bool?)] = []
        private var numbers = H264FrameNumbers()

        mutating func add(_ sample: CMSampleBuffer, decodeTime: CMTime, isSync: Bool) {
            let shown = sample.presentationTimeStamp
            guard decodeTime.isNumeric, shown.isNumeric else { return }
            add(decoded: decodeTime.seconds, shown: shown.seconds, isSync: isSync,
                followsLoss: numbers.followsLoss(sample, isSync: isSync))
        }

        mutating func add(decoded: Double, shown: Double, isSync: Bool, followsLoss: Bool?) {
            frames.append((decoded, shown, isSync, followsLoss))
        }

        /// From each gap to the next keyframe, as the frames up to it build on the lost ones. Gaps alone don't
        /// count: the frame rate may vary, or a recorder may have skipped frames.
        func lostParts() -> [CMTimeRange] {
            guard frames.contains(where: { $0.followsLoss == true }) else { return [] }
            // Unlike the times they're shown at, those of decoding are in order.
            let steps = zip(frames, frames.dropFirst()).map { $1.decoded - $0.decoded }
            let typical = steps.sorted()[steps.count / 2]
            guard typical > 0 else { return [] }
            let gaps = steps.indices.filter { index in
                steps[index] > typical * 1.5
                    && frames[(index + 1)...].lazy.compactMap(\.followsLoss).first == true
            }
            // How long after decoding a frame is shown at the earliest.
            let delay = frames.map { $0.shown - $0.decoded }.min() ?? 0
            var parts: [CMTimeRange] = []
            var next = frames.endIndex
            var nextKeyframe = (frames.map(\.shown).max() ?? 0) + typical
            for gap in gaps.reversed() {
                if let keyframe = frames[(gap + 1)..<next].first(where: \.isSync) { nextKeyframe = keyframe.shown }
                next = gap + 1
                let start = frames[gap].decoded + typical + delay
                guard start < nextKeyframe else { continue }
                parts.append(CMTimeRange(start: CMTime(seconds: start, preferredTimescale: 90_000),
                                         end: CMTime(seconds: nextKeyframe, preferredTimescale: 90_000)))
            }
            return parts.reversed()
        }
    }

    /// Notices open keyframes among the frames of a track, in decoding order; see `Result.openKeyframes`.
    private struct OpenKeyframes {
        let edits: [CMTimeMapping]
        private(set) var times: [CMTime] = []
        /// When the keyframes known to be open or not are shown. Another edit can show the same ones again.
        private(set) var known: Set<CMTime> = []
        /// The last keyframe, if it may be an open one.
        private var candidate: (shown: CMTime, decoded: CMTime, output: CMTime)?

        mutating func add(_ sample: CMSampleBuffer, decodeTime: CMTime, isSync: Bool) {
            let shown = sample.presentationTimeStamp
            if isSync {
                let output = sample.outputPresentationTimeStamp
                candidate = nil
                // The next edit may show another one at that time.
                guard !isAfterItsEdit(sample) else { return }
                known.insert(output)
                if FrameChecker.isH264WithoutIDR(sample) { candidate = (shown, decodeTime, output) }
            } else if let open = candidate, shown < open.shown {
                if open.output.isNumeric { times.append(open.output) }
                candidate = nil
            }
        }

        /// Whether an edit only needs this frame for those stored after it and shown before. The output time is where the
        /// edit would show it. One before the start of its edit counts, as the player has to start there.
        private func isAfterItsEdit(_ sample: CMSampleBuffer) -> Bool {
            guard sample.sampleAttachments.first?[.doNotDisplay] as? Bool == true else { return false }
            let time = sample.presentationTimeStamp, output = sample.outputPresentationTimeStamp
            let own = edits.filter { edit in
                guard edit.source.duration > .zero else { return false }
                let place = CMTimeMapTimeFromRangeToRange(time, fromRange: edit.source, toRange: edit.target)
                return CMTimeAbsoluteValue(place - output) <= roundingGap
            }
            return !own.isEmpty && own.allSatisfy { time >= $0.source.end - roundingGap }
        }

        /// If the last keyframe was also the last frame read, it isn't known whether it's open.
        mutating func forgetKeyframe(decodedAt lastRead: CMTime) {
            if let candidate, lastRead == candidate.decoded { known.remove(candidate.output) }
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
        // The frames of a MOV file can be in other files.
        var files = FileSizes(of: file)
        guard try files.size(for: frame) != nil else { return (false, [], []) }
        var missing: [CMTimeRange] = []
        var keyframes: [CMTimeRange] = []
        // The frames that are there, back from the next keyframe, or from the end.
        var dependent: CMTimeRange?
        // The start of what is missing since the next keyframe. Exports that start after it, with a frame stored
        // before the missing ones, still need all frames up to that keyframe.
        var missingStart: CMTime?
        // Usually the missing ones are the last ones, but frames can be stored in another order.
        repeat {
            if isCancelled() { throw CancellationError() }
            // The last one can have no duration. It's shown for a while anyway.
            let duration = frame.currentSampleDuration
            let shown = CMTimeRange(start: frame.presentationTimeStamp,
                                    duration: duration == .zero ? durationBefore(frame) : duration)
            if try files.isMissing(frame) {
                let part = dependent?.union(shown) ?? shown
                add(part, to: &missing)
                missingStart = min(missingStart ?? part.start, part.start)
                dependent = nil
            } else if frame.currentSampleSyncInfo.sampleIsFullSync.boolValue {
                keyframes.append(shown)
                missingStart = nil
                // Only frames shown before the keyframe can build on those before it.
                dependent = dependent.flatMap {
                    $0.start < shown.start ? CMTimeRange(start: $0.start, end: shown.start) : nil
                }
            } else {
                // Exports from a partial sync frame also contain frames before it, so those can't be missing.
                if frame.currentSampleSyncInfo.sampleIsPartialSync.boolValue { keyframes.append(shown) }
                if let missingStart, shown.start >= missingStart {
                    missing[missing.count - 1] = missing[missing.count - 1].union(shown)
                }
                dependent = dependent?.union(shown) ?? shown
            }
        } while (frame.decodeTimeStamp > lastRead || !missing.isEmpty) && frame.stepInDecodeOrder(byCount: -1) == -1
        return (lastRead == end, missing, keyframes)
    }

    /// For a frame without a duration, if that of the one before isn't known either.
    private static let typicalDuration = CMTime(value: 1, timescale: 30)

    /// How long the frame before this one lasts.
    private static func durationBefore(_ frame: AVSampleCursor) -> CMTime {
        if let previous = frame.copy() as? AVSampleCursor, previous.stepInDecodeOrder(byCount: -1) == -1,
           previous.currentSampleDuration > .zero { return previous.currentSampleDuration }
        return typicalDuration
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
                return shown(frames.missing, across: reorderingGap, edits: edits)
            }
            var files = FileSizes(of: file)
            var missing: [CMTimeRange] = []
            repeat {
                if isCancelled() { throw CancellationError() }
                // Uncompressed sound has tens of thousands of samples per second, and there can be hours of
                // it in one chunk. So this goes from the last sample of each chunk right to the first
                // missing one: they are stored one after another.
                var index = max(0, sample.currentSampleIndexInChunk)
                func move(to newIndex: Int64) {
                    _ = sample.stepInDecodeOrder(byCount: newIndex - index)
                    index = newIndex
                }
                if try files.isMissing(sample) {
                    let duration = sample.currentSampleDuration
                    var end = sample.presentationTimeStamp + duration
                    var first: Int64 = 0, last = index
                    // Often the whole chunk is missing.
                    move(to: 0)
                    if try files.isMissing(sample) { last = 0 } else { first = min(1, last) }
                    while first < last {
                        let middle = (first + last) / 2
                        move(to: middle)
                        if try files.isMissing(sample) {
                            last = middle
                        } else {
                            first = middle + 1
                        }
                    }
                    move(to: first)
                    var start = sample.presentationTimeStamp
                    if track.mediaType == .audio {
                        // Compressed sound also needs the packet before it. If an edit list shifts the sound,
                        // exports read a little more than two packets after their end, too.
                        let packet = packetDuration(of: sample) ?? duration
                        end = end + packet + leadTime(of: sample)
                        start = start - CMTimeMultiply(packet, multiplier: 3)
                    }
                    add(CMTimeRange(start: start, end: end), to: &missing)
                }
                move(to: 0)
            } while sample.stepInDecodeOrder(byCount: -1) == -1
            return shown(missing, edits: edits)
        }
    }

    /// How long packets of this sound usually are. A single one can be shorter, as at the end, or last longer if
    /// there's a gap after it. Nil if the format doesn't say. A damaged file can claim any sample rate.
    private static func packetDuration(of sample: AVSampleCursor) -> CMTime? {
        guard let format = sample.copyCurrentSampleFormatDescription().audioStreamBasicDescription,
              format.mFramesPerPacket > 0,
              let rate = CMTimeScale(exactly: format.mSampleRate.rounded()), rate > 0 else { return nil }
        return CMTime(value: CMTimeValue(format.mFramesPerPacket), timescale: rate)
    }

    /// How much more sound decoding needs before the packet right before the one to start with. Opus takes 80 ms
    /// to settle. Files say how many packets that is, but `currentSampleAudioDependencyInfo` doesn't.
    private static func leadTime(of sample: AVSampleCursor) -> CMTime {
        let format = sample.copyCurrentSampleFormatDescription()
        return format.mediaSubType == .opus ? CMTime(value: 80, timescale: 1000) : .zero
    }

    /// The asset's own file. It may not stay at its URL: the asset doesn't notice if the disk is renamed, or
    /// if another file replaces it.
    struct SourceFile {
        /// As the asset and its samples have it.
        private let url: URL?
        /// Where the file is now, as far as that's known.
        private let location: URL?
        private let openFile: FollowedItem?
        /// Used if the disk was disconnected.
        private let firstSize: UInt64?

        /// Can block if it `staysOpen`.
        init(of asset: AVAsset, at source: URL? = nil, staysOpen: Bool = false) {
            url = (asset as? AVURLAsset)?.url
            location = source ?? url
            openFile = staysOpen ? location.map(FollowedItem.init) : nil
            firstSize = openFile?.size
        }

        /// False if its disk was disconnected.
        var canRead: Bool { (openFile?.movedURL ?? location).map(Exporter.canRead) ?? false }

        /// The size of the file with these samples, which can be another one.
        func size(of storage: URL?) throws -> UInt64? {
            if let storage, storage.path != url?.path {
                do {
                    return try KeyframeScanner.size(of: storage)
                } catch {
                    // Without its folder, the disk may only have been renamed or disconnected.
                    guard [.fileNoSuchFile, .fileReadNoSuchFile].contains((error as? CocoaError)?.code),
                          FileManager.default.fileExists(atPath: storage.deletingLastPathComponent().path)
                    else { throw error }
                    // All its samples are missing, but those in other files may be there.
                    return 0
                }
            }
            // It can grow, as during a download.
            if let size = openFile?.size ?? firstSize { return size }
            return try location.map(KeyframeScanner.size)
        }
    }

    /// Remembers the sizes of the files that a track's samples are in, usually just one.
    private struct FileSizes {
        let file: SourceFile
        private var sizes: [URL?: UInt64?] = [:]
        /// Samples in a row are usually in the same file.
        private var last: (storage: URL?, size: UInt64?)?

        init(of file: SourceFile) { self.file = file }

        /// Whether the file ends before the end of the sample.
        mutating func isMissing(_ sample: AVSampleCursor) throws -> Bool {
            guard let size = try size(for: sample) else { return false }
            return KeyframeScanner.isMissing(sample.currentSampleStorageRange, fileSize: size)
        }

        /// Nil if it isn't known.
        mutating func size(for sample: AVSampleCursor) throws -> UInt64? {
            let storage = sample.currentChunkStorageURL
            if let last, last.storage == storage { return last.size }
            let size = try sizes[storage] ?? file.size(of: storage)
            sizes.updateValue(size, forKey: storage)
            last = (storage, size)
            return size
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

    /// If frames are stored in another order than they're shown in, single ones between missing ones may be
    /// there, but are of no use.
    private static let reorderingGap = CMTime(value: 1, timescale: 2)
    /// By default, only what is due to rounding.
    static let roundingGap = CMTime(value: 1, timescale: 1000)

    /// Where the edits show these parts of a track, joined if they are at most `gap` apart.
    static func shown(_ ranges: [CMTimeRange], across gap: CMTime = roundingGap,
                      edits: [CMTimeMapping]) -> [CMTimeRange] {
        merged(ranges, across: gap).flatMap { range in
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

    /// Joins ranges that overlap, or are at most `gap` apart.
    static func merged(_ ranges: [CMTimeRange], across gap: CMTime = roundingGap) -> [CMTimeRange] {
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
