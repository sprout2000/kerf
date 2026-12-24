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

    init(track: AVAssetTrack, segments: [AVAssetTrackSegment], duration: CMTime,
         frameRate: Double, timescale: CMTimeScale) {
        self.track = track
        self.edits = segments.filter { !$0.isEmpty }.map(\.timeMapping)
        self.duration = duration
        self.typicalFrame = CMTime(seconds: 1 / frameRate, preferredTimescale: timescale)
        self.tolerance = CMTime(value: 1, timescale: timescale)
    }

    /// Frame starts read from the asset, moved off the frame before if they were rounded down.
    func undoingRounding(of times: [CMTime]) -> [CMTime] {
        guard edits.contains(where: { $0.source.duration != $0.target.duration }) else { return times }
        return times.map { time in
            edits.last { $0.target.containsTime(time) }.map { undoingRounding(of: time, in: $0) } ?? time
        }
    }

    /// The exact start of the frame that starts at `time`, give or take rounding, if one does.
    func frameStart(at time: CMTime) -> CMTime? {
        let shown = time + tolerance
        guard let edit = edits.last(where: { $0.target.containsTime(shown) }) else { return nil }
        let mediaTime = self.mediaTime(shown, in: edit)
        guard let cursor = track.makeSampleCursor(presentationTimeStamp: mediaTime) else { return nil }
        let start = timelineTime(cursor.presentationTimeStamp, in: edit)
        return CMTimeAbsoluteValue(start - time) <= tolerance ? start : nil
    }

    /// `time` if the video has a frame then. Otherwise the start of the last frame before it, or of
    /// the first frame if there's none before. Audio that outlasts the video leaves such gaps.
    func timeWithFrame(near time: CMTime) -> CMTime {
        if edits.contains(where: { $0.target.containsTime(time) }) { return time }
        guard let edit = edits.last(where: { $0.target.end <= time }) else {
            return edits.first?.target.start ?? time
        }
        return lastFrame(of: edit) ?? time
    }

    /// How long the frame shown at `time` lasts.
    func frameDuration(at time: CMTime) -> CMTime {
        let next = self.time(from: time, by: 1)
        return next - self.time(from: next, by: -1)
    }

    /// The start of the frame `count` frames after the one shown at `time`, or before it if
    /// negative. The last step forward leads to the end of the video.
    func time(from time: CMTime, by count: Int) -> CMTime {
        var time = time
        for _ in 0..<abs(count) {
            time = count > 0 ? next(after: time) : previous(before: time)
        }
        return CMTimeClampToRange(time, range: CMTimeRange(start: .zero, end: duration))
    }

    private func next(after time: CMTime) -> CMTime {
        let time = time + tolerance
        guard let edit = edits.last(where: { $0.target.containsTime(time) }) else {
            let nextStart = edits.map(\.target.start).first { $0 > time } ?? duration
            return min(time - tolerance + typicalFrame, nextStart)
        }
        let mediaTime = self.mediaTime(time, in: edit)
        guard let cursor = track.makeSampleCursor(presentationTimeStamp: mediaTime) else {
            return time - tolerance + typicalFrame
        }
        guard cursor.stepInPresentationOrder(byCount: 1) == 1,
              cursor.presentationTimeStamp < edit.source.end
        else { return edit.target.end }
        return timelineTime(cursor.presentationTimeStamp, in: edit)
    }

    private func previous(before time: CMTime) -> CMTime {
        var time = time + tolerance
        if let edit = edits.last(where: { $0.target.containsTime(time) }) {
            let mediaTime = self.mediaTime(time, in: edit)
            guard let cursor = track.makeSampleCursor(presentationTimeStamp: mediaTime) else {
                return time - tolerance - typicalFrame
            }
            if cursor.presentationTimeStamp > edit.source.start,
               cursor.stepInPresentationOrder(byCount: -1) == -1 {
                return timelineTime(cursor.presentationTimeStamp, in: edit)
            }
            // Already on the first frame of this edit.
            time = edit.target.start + tolerance
        }
        guard let edit = edits.last(where: { $0.target.end <= time }) else { return .zero }
        // No frames between that edit and this time. Its end may have been rounded up, on top of
        // the tolerance already added.
        if time - edit.target.end > tolerance + tolerance {
            return max(time - tolerance - typicalFrame, edit.target.end)
        }
        return lastFrame(of: edit) ?? time - tolerance - typicalFrame
    }

    private func lastFrame(of edit: CMTimeMapping) -> CMTime? {
        track.makeSampleCursor(presentationTimeStamp: edit.source.end - tolerance)
            .map { timelineTime($0.presentationTimeStamp, in: edit) }
    }

    /// The time of the sample shown at `time`. A freeze frame shows the same one all along: its
    /// source has no length, which can't be mapped to or from.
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
