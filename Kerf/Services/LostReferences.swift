import AVFoundation

/// Exports that lack frames which others need.
///
/// An export that starts between two keyframes also has the frames since the keyframe, but hidden. The system leaves out
/// those that no other frame needs, according to the file. The AV1 files that FFmpeg makes with SVT-AV1 say so of frames
/// that are needed. Nothing can then be shown up to the next keyframe, and the system reports no error.
enum LostReferences {
    /// Whether an exported track lacks frames that one of its parts needs. `parts` maps those of the source to their
    /// place in the exported track.
    static func areMissing(in exported: FrameStepper, parts: [CMTimeMapping], of source: FrameStepper,
                           isCancelled: () -> Bool) -> Bool {
        parts.contains { part in
            // The system may leave a short gap before the first picture.
            guard !isCancelled(), let savedStart = exported.firstTimeWithFrame(from: part.target.start) else { return false }
            let gap = savedStart - part.target.start
            // Its length may have been rounded down, to before the frame.
            let start = part.source.start + (gap > .zero ? gap + KeyframeScanner.roundingGap : gap)
            guard start < part.source.end,
                  let original = source.framesSinceKeyframe(at: start),
                  let saved = exported.framesSinceKeyframe(at: savedStart),
                  saved.count < original.count else { return false }
            // They may really not have been needed, so only the pictures tell.
            let end = min(source.nextKeyframe(after: start) ?? part.source.end, part.source.end)
            let first = source.frameRange(at: start)
            let last = end - KeyframeScanner.roundingGap
            let shown = CMTimeRange(start: first.start, end: last > start ? last : end)
            // Rounding can move both ends a little, to where a merge shows the range before or after this one. But not
            // past the first frame, or all of a very short part.
            let shortest = min(first.end - start, shown.duration)
            let margin = min(KeyframeScanner.roundingGap, CMTimeMultiplyByRatio(shortest, multiplier: 1, divisor: 2))
            let place = CMTimeRange(start: savedStart + margin, end: savedStart + shown.duration)
            return !showsSamePictures(exported, in: place, as: source, in: shown,
                                      keyframe: original.keyframe, isCancelled: isCancelled)
        }
    }

    private static func showsSamePictures(_ exported: FrameStepper, in place: CMTimeRange, as source: FrameStepper,
                                          in range: CMTimeRange, keyframe: CMTime, isCancelled: () -> Bool) -> Bool {
        // From the keyframe on, as the system leaves out the same frames when it starts to read later.
        guard let originals = Pictures(of: source.track, in: CMTimeRange(start: keyframe, end: range.end)),
              let saved = Pictures(of: exported.track, in: place) else { return true }
        defer {
            originals.stop()
            saved.stop()
        }
        var hasCompared = false
        while !isCancelled() {
            /// Nil to go on.
            let result: Bool? = autoreleasepool {
                // If the source can't be shown from there either, there's nothing to compare with. The export then has to
                // show something at least.
                guard let original = originals.next(from: range.start - KeyframeScanner.roundingGap) else {
                    return hasCompared || saved.next() != nil || originals.lacksDecoder || saved.lacksDecoder
                }
                // Rounding may leave out the last one.
                guard let picture = saved.next() else {
                    return saved.lacksDecoder || hasCompared && !saved.hasFailed && originals.next() == nil
                }
                return Pictures.areEqual(original, picture) ? nil : false
            }
            if let result { return result }
            hasCompared = true
        }
        return true
    }
}

/// The decoded pictures of a track.
private final class Pictures {
    private let reader: AVAssetReader
    private let output: AVAssetReaderTrackOutput

    init?(of track: AVAssetTrack, in range: CMTimeRange) {
        guard let asset = track.asset, let reader = try? AVAssetReader(asset: asset) else { return nil }
        let format = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        output = AVAssetReaderTrackOutput(track: track,
                                          outputSettings: [kCVPixelBufferPixelFormatTypeKey as String: format])
        output.alwaysCopiesSampleData = false
        guard reader.canAdd(output) else { return nil }
        reader.add(output)
        reader.timeRange = range
        self.reader = reader
        reader.startReading()
    }

    var hasFailed: Bool { reader.status == .failed }

    /// Tells nothing about the file. If frames are missing, the error is another one.
    var lacksDecoder: Bool {
        [.decoderNotFound, .decoderTemporarilyUnavailable].contains((reader.error as? AVError)?.code)
    }

    func stop() { reader.cancelReading() }

    /// The next one that starts at `time` or later.
    func next(from time: CMTime = .negativeInfinity) -> CVPixelBuffer? {
        while let sample = output.copyNextSampleBuffer() {
            if let picture = sample.imageBuffer, sample.presentationTimeStamp >= time { return picture }
        }
        return nil
    }

    static func areEqual(_ a: CVPixelBuffer, _ b: CVPixelBuffer) -> Bool {
        guard CVPixelBufferGetPlaneCount(a) == CVPixelBufferGetPlaneCount(b) else { return false }
        for picture in [a, b] { CVPixelBufferLockBaseAddress(picture, .readOnly) }
        defer { for picture in [a, b] { CVPixelBufferUnlockBaseAddress(picture, .readOnly) } }
        return (0..<CVPixelBufferGetPlaneCount(a)).allSatisfy { plane in
            let (width, height) = (CVPixelBufferGetWidthOfPlane(a, plane), CVPixelBufferGetHeightOfPlane(a, plane))
            guard width == CVPixelBufferGetWidthOfPlane(b, plane), height == CVPixelBufferGetHeightOfPlane(b, plane),
                  let first = CVPixelBufferGetBaseAddressOfPlane(a, plane),
                  let second = CVPixelBufferGetBaseAddressOfPlane(b, plane) else { return false }
            let (firstRow, secondRow) = (CVPixelBufferGetBytesPerRowOfPlane(a, plane),
                                         CVPixelBufferGetBytesPerRowOfPlane(b, plane))
            // The second plane has two values for each of its pixels. The rest of a row is undefined.
            let length = width * (plane + 1)
            return (0..<height).allSatisfy { memcmp(first + $0 * firstRow, second + $0 * secondRow, length) == 0 }
        }
    }
}
