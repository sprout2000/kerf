import AVFoundation

/// Finds the frames next to a given time from the actual samples of a video track, so it's
/// also right in the middle of a frame and at variable frame rates.
///
/// Times are on the asset's timeline. Sample cursors ignore edit lists, so each edit maps
/// between the two.
struct FrameStepper {
    let track: AVAssetTrack
    private let edits: [CMTimeMapping]
    private let duration: CMTime
    /// The step where the track has no frames, such as after the end of a shorter video track.
    private let typicalFrame: CMTime
    /// Absorbs rounding, so a time that means a frame isn't taken for the one before it.
    private let tolerance: CMTime
    /// When the first frame appears.
    private(set) var firstFrame: CMTime?

    init(track: AVAssetTrack, segments: [AVAssetTrackSegment], duration: CMTime,
         frameRate: Double, timescale: CMTimeScale) {
        self.track = track
        let tolerance = CMTime(value: 1, timescale: timescale)
        // An edit that only starts right at the end is never shown.
        self.edits = segments.filter { !$0.isEmpty && $0.timeMapping.target.start + tolerance < duration }
            .map { Self.trimmed($0.timeMapping, to: duration) }
        self.duration = duration
        self.typicalFrame = CMTime(seconds: 1 / frameRate, preferredTimescale: timescale)
        self.tolerance = tolerance
        for edit in edits {
            guard let cursor = cursor(at: edit.target.start, in: edit),
                  let start = shownStart(of: cursor, in: edit) else { continue }
            firstFrame = start
            break
        }
    }

    /// What a stepper needs to know about a track.
    struct Source {
        let track: AVAssetTrack
        let segments: [AVAssetTrackSegment]
        let duration: CMTime
        let frameRate: Double
        let timescale: CMTimeScale

        init(_ track: AVAssetTrack, duration: CMTime) async throws {
            let (trackScale, segments) = try await track.load(.naturalTimeScale, .segments)
            self.track = track
            self.segments = segments
            self.duration = duration
            self.frameRate = try await FrameStepper.frameRate(of: track) ?? 30
            self.timescale = FrameStepper.timescale(for: trackScale)
        }

        /// Finds the first frame in what is already loaded, without reading the file.
        func frames() -> FrameStepper {
            FrameStepper(track: track, segments: segments, duration: duration, frameRate: frameRate,
                         timescale: timescale)
        }
    }

    /// A multiple of the track's timescale, so frame times convert without rounding.
    static func timescale(for trackScale: CMTimeScale) -> CMTimeScale {
        trackScale > 0 ? trackScale * max(1, 90_000 / trackScale) : 90_000
    }

    /// Nil if the track doesn't say.
    static func frameRate(of track: AVAssetTrack) async throws -> Double? {
        let (nominal, minFrame) = try await track.load(.nominalFrameRate, .minFrameDuration)
        let minSeconds = minFrame.seconds
        // `nominalFrameRate` is a Float; at a constant rate the frame duration is
        // exact (24000/1001), so frame times don't drift in long videos.
        if minSeconds > 0, nominal <= 0 || abs(Double(nominal) * minSeconds - 1) < 1e-5 {
            return 1 / minSeconds
        }
        // Not the frame duration: on variable-frame-rate video the shortest frame
        // interval can be much shorter than the typical one.
        return nominal > 0 ? Double(nominal) : nil
    }

    /// The video may end a little before its track does.
    private static func trimmed(_ edit: CMTimeMapping, to duration: CMTime) -> CMTimeMapping {
        guard edit.target.end > duration else { return edit }
        let target = CMTimeRange(start: edit.target.start, end: duration)
        // A freeze frame's source has no length to trim.
        guard edit.source.duration > .zero else { return CMTimeMapping(source: edit.source, target: target) }
        // Equal lengths stay exactly equal: they mean that the speed is unchanged.
        let length = edit.source.duration == edit.target.duration ? target.duration
            : CMTimeMapDurationFromRangeToRange(target.duration, fromRange: edit.target, toRange: edit.source)
        return CMTimeMapping(source: CMTimeRange(start: edit.source.start, duration: length), target: target)
    }

    /// Frame starts read from the asset, moved off the frame before if they were rounded down.
    func undoingRounding(of times: [CMTime]) -> [CMTime] {
        guard edits.contains(where: { $0.source.duration != $0.target.duration }) else { return times }
        return times.map { time in
            edit(at: time).map { undoingRounding(of: time, in: $0) } ?? time
        }
    }

    /// The exact start of the frame that starts at `time`, give or take rounding, if one does.
    func frameStart(at time: CMTime) -> CMTime? {
        let shown = time + tolerance
        guard let edit = edit(at: shown), let cursor = cursor(at: shown, in: edit) else { return nil }
        let start = timelineTime(cursor.presentationTimeStamp, in: edit)
        return CMTimeAbsoluteValue(start - time) <= tolerance ? start : nil
    }

    /// `time` if the video has a frame then. Otherwise the start of the last frame before it, or of
    /// the first frame if there's none before. Audio that outlasts the video leaves such gaps.
    func timeWithFrame(near time: CMTime) -> CMTime {
        // Streams that start with sound only count the video from the start, too.
        if let firstFrame, time < firstFrame { return firstFrame }
        // Even an edit has none if it starts before the first frame of the track.
        if let edit = edit(at: time),
           cursor(at: time, in: edit)?.presentationTimeStamp ?? .negativeInfinity
               <= mediaTime(time + tolerance, in: edit) { return time }
        let earlier = edits.filter { $0.target.end <= time }
        if earlier.isEmpty { return edits.first?.target.start ?? time }
        return earlier.reversed().lazy.compactMap { edit in
            lastFrame(of: edit).flatMap { shownStart(of: $0, in: edit) }
        }.first ?? time
    }

    /// `time` if a frame is shown then, or else when the next one appears. Nil if there's none.
    func firstTimeWithFrame(from time: CMTime) -> CMTime? {
        if shownFrame(at: time + tolerance) != nil { return time }
        return edits.lazy.filter { $0.target.end > time + tolerance }.compactMap { edit in
            cursor(at: max(edit.target.start, time), in: edit).flatMap { shownStart(of: $0, in: edit) }
        }.first { $0 >= time }
    }

    /// How long the frame shown at `time` lasts.
    func frameDuration(at time: CMTime) -> CMTime { frameRange(at: time).duration }

    /// When the frame shown at `time` starts and ends.
    func frameRange(at time: CMTime) -> CMTimeRange {
        // Even if the next stop is a little later; see `time(from:by:)`.
        let next = min(next(after: time).time, duration)
        return CMTimeRange(start: self.time(from: next, by: -1), end: next)
    }

    /// How long before `time` the frame shown then starts, even if that is before the edit it's in.
    /// Nil if there's no frame, or if it's a freeze frame.
    func age(ofFrameAt time: CMTime) -> CMTime? {
        guard let (edit, cursor) = shownFrame(at: time), edit.source.duration > .zero else { return nil }
        let age = mediaTime(time, in: edit) - cursor.presentationTimeStamp
        // At the speed of the edit.
        return CMTimeMultiplyByFloat64(age, multiplier: edit.target.duration.seconds / edit.source.duration.seconds)
    }

    /// `time`, or the start of the last frame before it that an export can start with.
    ///
    /// In HEVC videos with open GOPs, a few frames shown just before a keyframe are stored after it, but
    /// need the GOP before, too. If the file doesn't say what kind of keyframe that is, as those from x265 and
    /// FFmpeg, the system only exports from the keyframe on, and leaves them out. The same goes for some H.264 videos.
    func exportableStart(at time: CMTime) -> CMTime {
        let shown = time + tolerance
        guard let edit = edit(at: shown) else { return time }
        var start = time
        while let cursor = cursor(at: start + tolerance, in: edit), Self.needsEarlierGOP(cursor) {
            let earlier = previous(before: start)
            // The edit itself starts with such a frame, so going back further wouldn't help.
            guard earlier < start, earlier >= edit.target.start else { return time }
            start = earlier
        }
        return start
    }

    /// Whether the frame is stored after a keyframe that is shown later and of an unknown kind. Moves the cursor.
    private static func needsEarlierGOP(_ cursor: AVSampleCursor) -> Bool {
        let shown = cursor.presentationTimeStamp
        // Such frames come right after their keyframe, so there's no need to go through a long GOP.
        for _ in 0..<64 {
            if cursor.currentSampleSyncInfo.sampleIsFullSync.boolValue {
                let kind = kCMSampleAttachmentKey_HEVCSyncSampleNALUnitType as String
                return cursor.presentationTimeStamp > shown && cursor.currentSampleDependencyAttachments?[kind] == nil
            }
            guard cursor.stepInDecodeOrder(byCount: -1) == -1 else { return false }
        }
        return false
    }

    /// When the last IDR frame up to the one shown at `time` is shown. Unlike at other keyframes of H.264 videos, decoding
    /// can always start there. Nil in other videos, or if there's none for a long time or the edit doesn't show it.
    /// Reads from the file.
    func lastIDRFrame(upTo time: CMTime) -> CMTime? {
        guard let (edit, cursor) = shownFrame(at: time + tolerance), let asset = track.asset,
              cursor.copyCurrentSampleFormatDescription().mediaSubType == .h264 else { return nil }
        let generator = AVSampleBufferGenerator(asset: asset, timebase: nil)
        // Decoding everything since then shouldn't take forever.
        let earliest = cursor.presentationTimeStamp - CMTime(value: 600, timescale: 1)
        while cursor.presentationTimeStamp >= earliest {
            if cursor.currentSampleSyncInfo.sampleIsFullSync.boolValue {
                guard let sample = try? generator.makeSampleBuffer(for: AVSampleBufferRequest(start: cursor))
                else { return nil }
                if !FrameChecker.isH264WithoutIDR(sample) {
                    // A reader that starts later, where the edit does, never returns.
                    // One that starts in an earlier edit sometimes doesn't, either.
                    guard cursor.presentationTimeStamp >= edit.source.start else { return nil }
                    return timelineTime(cursor.presentationTimeStamp, in: edit)
                }
            }
            guard cursor.stepInDecodeOrder(byCount: -1) == -1 else { return nil }
        }
        return nil
    }

    /// How many frames are stored from the last keyframe up to the one shown at `time`, and when that keyframe is shown.
    /// Nil if there's no frame, or if it has no keyframe.
    func framesSinceKeyframe(at time: CMTime) -> (count: Int, keyframe: CMTime)? {
        guard let (edit, cursor) = shownFrame(at: time + tolerance), var index = self.index(of: edit) else { return nil }
        var count = 0
        while !cursor.currentSampleSyncInfo.sampleIsFullSync.boolValue {
            guard cursor.stepInDecodeOrder(byCount: -1) == -1 else { return nil }
            count += 1
        }
        let keyframe = cursor.presentationTimeStamp
        // Often an earlier edit shows it, as where the speed changes.
        while keyframe < edits[index].source.start, goesOn(at: index) { index -= 1 }
        let isShown = edits[index].source.start <= keyframe
        return (count, timelineTime(keyframe, in: isShown ? edits[index] : edit))
    }

    /// When the first keyframe after the frame shown at `time` is shown, or when the video goes on elsewhere, if that
    /// comes first. Nil if there's neither.
    func nextKeyframe(after time: CMTime) -> CMTime? {
        guard let (edit, cursor) = shownFrame(at: time + tolerance), var index = self.index(of: edit) else { return nil }
        while cursor.stepInDecodeOrder(byCount: 1) == 1 {
            while cursor.presentationTimeStamp >= edits[index].source.end {
                guard index + 1 < edits.count, goesOn(at: index + 1) else { return edits[index].target.end }
                index += 1
            }
            if cursor.currentSampleSyncInfo.sampleIsFullSync.boolValue {
                return timelineTime(cursor.presentationTimeStamp, in: edits[index])
            }
        }
        return nil
    }

    /// The edit that shows `time`. Nil where the track has no frames.
    private func edit(at time: CMTime) -> CMTimeMapping? { edits.last { $0.target.containsTime(time) } }

    private func index(of edit: CMTimeMapping) -> Int? { edits.firstIndex { $0.target == edit.target } }

    /// Whether the edit shows what comes right after the one before it, such as at another speed.
    private func goesOn(at index: Int) -> Bool {
        guard index > 0 else { return false }
        let (last, next) = (edits[index - 1], edits[index])
        return [next.source.start - last.source.end, next.target.start - last.target.end]
            .allSatisfy { CMTimeAbsoluteValue($0) <= KeyframeScanner.roundingGap }
    }

    /// The size of the data of the frame shown at `time`, in bytes. Nil if there's no frame.
    func dataSize(ofFrameAt time: CMTime) -> Int64? {
        shownFrame(at: time)?.cursor.currentSampleStorageRange.length
    }

    /// Whether the data of the frame shown at `time` is the same as that of others with the same picture, as in
    /// uncompressed and DV videos. In H.264 and HEVC, it also has the frame's number.
    func dataOnlyDependsOnPicture(at time: CMTime) -> Bool {
        guard let cursor = shownFrame(at: time)?.cursor else { return false }
        return cursor.currentSampleSyncInfo.sampleIsFullSync.boolValue
            && !FrameChecker.hasNumberedFrames(cursor.copyCurrentSampleFormatDescription())
    }

    /// The data of the frame shown at `time`. Nil if there's no frame, or if it can't be read.
    func data(ofFrameAt time: CMTime) -> Data? {
        // Unlike the file at its URL, the asset stays the same if that is replaced.
        guard let cursor = shownFrame(at: time)?.cursor, let asset = track.asset,
              let sample = try? AVSampleBufferGenerator(asset: asset, timebase: nil)
                  .makeSampleBuffer(for: AVSampleBufferRequest(start: cursor)) else { return nil }
        return try? sample.dataBuffer?.dataBytes()
    }

    /// A cursor on the frame shown at `time`, and the edit that shows it. Nil if there's no frame.
    private func shownFrame(at time: CMTime) -> (edit: CMTimeMapping, cursor: AVSampleCursor)? {
        guard let edit = edit(at: time),
              let cursor = cursor(at: time, in: edit),
              // Before the first frame, the cursor is already on it.
              cursor.presentationTimeStamp <= mediaTime(time, in: edit) else { return nil }
        return (edit, cursor)
    }

    /// The start of the frame `count` frames after the one shown at `time`, or before it if
    /// negative. The last step forward leads to the end of the video.
    func time(from time: CMTime, by count: Int) -> CMTime {
        var time = time
        for _ in 0..<abs(count) {
            if count > 0 {
                let next = next(after: time)
                // An edit may start right before a frame.
                time = (next.isFrame ? nil : frameStart(at: next.time)) ?? next.time
            } else {
                time = previous(before: time)
            }
        }
        return CMTimeClampToRange(time, range: CMTimeRange(start: .zero, end: duration))
    }

    /// When the frame shown at `time` ends, and whether that's where another one of the same edit starts.
    private func next(after time: CMTime) -> (time: CMTime, isFrame: Bool) {
        let shown = time + tolerance
        guard let edit = edit(at: shown) else {
            let nextStart = edits.map(\.target.start).first { $0 > shown } ?? duration
            return (min(time + typicalFrame, nextStart), false)
        }
        guard let cursor = cursor(at: shown, in: edit) else { return (time + typicalFrame, false) }
        // Before the first frame, the cursor is already on the next one.
        if cursor.presentationTimeStamp > mediaTime(shown, in: edit) || cursor.stepInPresentationOrder(byCount: 1) == 1,
           cursor.presentationTimeStamp < edit.source.end {
            let start = timelineTime(cursor.presentationTimeStamp, in: edit)
            // Otherwise it's too short to stop there; see `previous`.
            if start < edit.target.end - tolerance { return (start, true) }
        }
        return (edit.target.end, false)
    }

    private func previous(before time: CMTime) -> CMTime {
        var time = time
        let shown = time + tolerance
        if let edit = edit(at: shown) {
            guard let cursor = cursor(at: shown, in: edit) else { return time - typicalFrame }
            let start = edit.target.start
            // A frame that starts within the tolerance counts as shown from the start of the edit.
            if cursor.presentationTimeStamp > mediaTime(start + tolerance, in: edit) {
                if cursor.stepInPresentationOrder(byCount: -1) == -1 {
                    return timelineTime(cursor.presentationTimeStamp, in: edit)
                }
                // Before the first frame, there's no picture since the start of the edit.
                if time > start + tolerance { return start }
            }
            // Already on the first frame of this edit.
            time = start
        }
        for edit in edits.reversed() where edit.target.end <= time + tolerance {
            // No frames between that edit and this time.
            if time - edit.target.end > tolerance { return max(time - typicalFrame, edit.target.end) }
            guard let cursor = lastFrame(of: edit) else { return time - typicalFrame }
            let latest = edit.target.end - tolerance
            // The time may already mean a frame that starts right at the end.
            if timelineTime(cursor.presentationTimeStamp, in: edit) >= latest,
               cursor.presentationTimeStamp > edit.source.start {
                _ = cursor.stepInPresentationOrder(byCount: -1)
            }
            let start = shownStart(of: cursor, in: edit) ?? edit.target.start
            if start < latest { return start }
            // Too short to stop there.
            time = edit.target.start
        }
        return time - typicalFrame
    }

    /// A cursor on the last sample that the edit shows, or on the first one of the track if that comes later.
    private func lastFrame(of edit: CMTimeMapping) -> AVSampleCursor? {
        track.makeSampleCursor(presentationTimeStamp: max(edit.source.end - tolerance, edit.source.start))
    }

    /// When the edit starts to show the frame found for it. Nil if it doesn't: that's the first one of a
    /// track that starts later.
    private func shownStart(of cursor: AVSampleCursor, in edit: CMTimeMapping) -> CMTime? {
        let start = cursor.presentationTimeStamp
        guard start < edit.source.end || start <= edit.source.start else { return nil }
        return timelineTime(start, in: edit)
    }

    /// A cursor on the sample shown at `time`, or on the first one if there's none yet.
    private func cursor(at time: CMTime, in edit: CMTimeMapping) -> AVSampleCursor? {
        track.makeSampleCursor(presentationTimeStamp: mediaTime(time, in: edit))
    }

    /// A freeze frame shows the same sample all along: its source has no length, which can't be
    /// mapped to or from.
    private func mediaTime(_ time: CMTime, in edit: CMTimeMapping) -> CMTime {
        guard edit.source.duration > .zero else { return edit.source.start }
        return CMTimeMapTimeFromRangeToRange(time, fromRange: edit.target, toRange: edit.source)
    }

    /// An edit may start in the middle of a frame, which is then shown from the edit's start.
    private func timelineTime(_ mediaTime: CMTime, in edit: CMTimeMapping) -> CMTime {
        guard edit.source.duration > .zero else { return edit.target.start }
        let time = CMTimeMapTimeFromRangeToRange(max(mediaTime, edit.source.start),
                                                 fromRange: edit.source, toRange: edit.target)
        return undoingRounding(of: time, in: edit)
    }

    /// At a changed speed, frame starts on the timeline may be rounded down, to just before the
    /// frame. This moves them on by less than the tolerance.
    private func undoingRounding(of time: CMTime, in edit: CMTimeMapping) -> CMTime {
        guard edit.source.duration != edit.target.duration, time > edit.target.start else { return time }
        return time + CMTimeMultiplyByRatio(tolerance, multiplier: 1, divisor: 4)
    }
}
