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

    /// A timescale that expresses every frame's start exactly. Edits start on the movie's time grid,
    /// which can shift frames off the track's own.
    static func timescale(trackScale: CMTimeScale, segments: [AVAssetTrackSegment]) -> CMTimeScale {
        guard trackScale > 0 else { return 90_000 }
        let edits = segments.filter { !$0.isEmpty }.map(\.timeMapping)
        var common = Int64(trackScale)
        for start in edits.flatMap({ [$0.target.start, $0.source.start] }) where start.isNumeric && start.value != 0 {
            var (a, b) = (common, Int64(start.timescale))
            while b != 0 { (a, b) = (b, a % b) }
            common *= Int64(start.timescale) / a
            // Too fine to be worth it. Off the track's grid, times are then rounded.
            if common > 1_000_000 { common = Int64(trackScale); break }
        }
        return CMTimeScale(common * max(1, 90_000 / common))
    }

    /// `time`, or if there's no frame then, the last one before it. That happens where the audio is
    /// longer than the video. Before the first frame, it's that one.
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
        let mediaTime = CMTimeMapTimeFromRangeToRange(time, fromRange: edit.target, toRange: edit.source)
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
            let mediaTime = CMTimeMapTimeFromRangeToRange(time, fromRange: edit.target, toRange: edit.source)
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
        // No frames between that edit and this time.
        if time - edit.target.end > tolerance {
            return max(time - tolerance - typicalFrame, edit.target.end)
        }
        return lastFrame(of: edit) ?? time - tolerance - typicalFrame
    }

    private func lastFrame(of edit: CMTimeMapping) -> CMTime? {
        track.makeSampleCursor(presentationTimeStamp: edit.source.end - tolerance)
            .map { timelineTime($0.presentationTimeStamp, in: edit) }
    }

    /// An edit may start in the middle of a frame, which is then shown from the edit's start.
    private func timelineTime(_ mediaTime: CMTime, in edit: CMTimeMapping) -> CMTime {
        CMTimeMapTimeFromRangeToRange(max(mediaTime, edit.source.start), fromRange: edit.source, toRange: edit.target)
    }
}
