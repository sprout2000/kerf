@preconcurrency import AVFoundation
import VideoToolbox

/// The picture of a single frame, as it's shown.
enum SnapshotReader {
    /// The frame shown at a time.
    struct Frame {
        let time: CMTime
        /// When it appears, and the last time before it that decoding can start at. Nil if they aren't known.
        private(set) var start: CMTime?
        private(set) var decodingStart: CMTime?

        init(at time: CMTime, in frameStepper: FrameStepper?) {
            self.time = time
            start = frameStepper?.frameRange(at: time).start
            decodingStart = frameStepper?.exportableStart(at: time)
        }
    }

    /// `patience` is how long to wait for the way that is right more often before trying the other one.
    static func image(of asset: AVAsset, _ frame: Frame, patience: Duration = .seconds(3)) async throws -> CGImage {
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
        @Sendable func picture(from decodingStart: CMTime?) async -> CGImage? {
            guard let start = frame.start, let decodingStart, decodingStart < start else { return nil }
            return try? await image(of: asset, ofFrameAt: start, readingFrom: decodingStart)
        }
        // The generator starts to decode at the keyframe that some frames of videos with open GOPs are stored after.
        // But they also need the GOP before. In some H.264 videos, the result is a broken picture, not an error.
        // These are only a few frames. But without an IDR frame before them, the reader may never return.
        let reading = Task { await picture(from: frame.decodingStart) }
        let limit = Task {
            try await Task.sleep(for: patience)
            reading.cancel()
        }
        defer { limit.cancel() }
        if let image = await reading.value { return image }
        do {
            return try await generator.image(at: frame.time).image
        } catch {
            guard let start = frame.start else { throw error }
            // It may only have been slow. Now there's no other way.
            if reading.isCancelled, let image = await picture(from: frame.decodingStart) { return image }
            // In H.264 videos with open GOPs, it often can't decode any other frame of the GOP either.
            if let image = await picture(from: try? await lastIDRFrame(of: asset, upTo: start)) { return image }
            throw error
        }
    }

    private static func lastIDRFrame(of asset: AVAsset, upTo time: CMTime) async throws -> CMTime? {
        guard let track = try await MediaSummary.shownVideoTracks(in: asset.load(.tracks)).first else { return nil }
        let source = try await FrameStepper.Source(track, duration: asset.load(.duration))
        return try await BlockingIO.run { _ in source.frames().lastIDRFrame(upTo: time) }
    }

    /// Decodes everything from `decodingStart` up to the frame that appears at `start`. Nil if that one has no picture.
    static func image(of asset: AVAsset, ofFrameAt start: CMTime,
                      readingFrom decodingStart: CMTime) async throws -> CGImage? {
        guard let track = try await MediaSummary.shownVideoTracks(in: asset.load(.tracks)).first else { return nil }
        // The generator only shows the first track, too. With the others, the picture could be larger, and the reader
        // would need them all.
        let shown = AVMutableComposition()
        guard let only = shown.addMutableTrack(withMediaType: .video, preferredTrackID: track.trackID) else { return nil }
        let (timeRange, size, transform, formats) = try await track.load(
            .timeRange, .naturalSize, .preferredTransform, .formatDescriptions)
        try only.insertTimeRange(timeRange, of: track, at: timeRange.start)
        // Streams need the shape of the pixels as well.
        let shownSize = await MediaSummary.shownSize(of: track, size, formats.first)
        let scale = size.width > 0 && size.height > 0
            ? CGAffineTransform(scaleX: shownSize.width / size.width, y: shownSize.height / size.height) : .identity
        only.preferredTransform = scale.concatenating(transform)
        // Rotates the picture and applies the shape of the pixels, like the generator.
        let composition = try await AVMutableVideoComposition.videoComposition(withPropertiesOf: shown)
        // With several video tracks, the pictures would come at a constant rate otherwise.
        composition.sourceTrackIDForFrameTiming = track.trackID
        // Unlike that of a file, the size of a composition doesn't take the rotation into account.
        let rotated = CGRect(origin: .zero, size: shownSize).applying(transform)
        // The reader would raise an exception. Some files don't say how large the track is.
        guard rotated.width > 0, rotated.height > 0 else { return nil }
        composition.renderSize = rotated.size
        // As exact as what the generator returns.
        let hasDeepColor = formats.contains { ($0.extensions[.bitsPerComponent]?.propertyListRepresentation as? Int ?? 8) > 8 }
        let pixelFormat = hasDeepColor ? kCVPixelFormatType_64RGBALE : kCVPixelFormatType_32BGRA

        return try await BlockingIO.run { isCancelled in
            let reader = try AVAssetReader(asset: asset)
            let output = AVAssetReaderVideoCompositionOutput(
                videoTracks: [track],
                videoSettings: [kCVPixelBufferPixelFormatTypeKey as String: pixelFormat])
            output.videoComposition = composition
            guard reader.canAdd(output) else { return nil }
            reader.add(output)
            reader.timeRange = CMTimeRange(start: decodingStart, end: start + KeyframeScanner.roundingGap)
            guard reader.startReading() else { return nil }
            defer { reader.cancelReading() }
            func distance(_ sample: CMSampleBuffer) -> CMTime { CMTimeAbsoluteValue(sample.presentationTimeStamp - start) }
            var last: CMSampleBuffer?
            var isAtEnd = false
            while !isCancelled(), !isAtEnd {
                // There can be many.
                autoreleasepool {
                    let sample = output.copyNextSampleBuffer()
                    isAtEnd = sample == nil
                    guard let sample, sample.imageBuffer != nil else { return }
                    // The next one may start right after it.
                    if let last, distance(last) <= distance(sample) { return }
                    last = sample
                }
            }
            // The reader leaves out damaged frames without an error.
            guard reader.status == .completed, let last, let picture = last.imageBuffer,
                  distance(last) <= KeyframeScanner.roundingGap
            else { return nil }
            var image: CGImage?
            VTCreateCGImageFromCVPixelBuffer(picture, options: nil, imageOut: &image)
            return image
        }
    }
}
