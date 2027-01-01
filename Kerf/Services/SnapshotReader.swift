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

    static func image(of asset: AVAsset, _ frame: Frame) async throws -> CGImage {
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
        do {
            return try await generator.image(at: frame.time).image
        } catch {
            // The generator starts to decode at the keyframe that some frames of HEVC videos with open GOPs are
            // stored after. But they also need the GOP before.
            guard let start = frame.start else { throw error }
            func picture(from decodingStart: CMTime?) async -> CGImage? {
                guard let decodingStart, decodingStart < start else { return nil }
                return try? await image(of: asset, ofFrameAt: start, readingFrom: decodingStart)
            }
            if let image = await picture(from: frame.decodingStart) { return image }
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
        composition.renderSize = CGSize(width: abs(rotated.width), height: abs(rotated.height))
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
            var last: CMSampleBuffer?
            var isAtEnd = false
            while !isCancelled(), !isAtEnd {
                // There can be many.
                autoreleasepool {
                    let sample = output.copyNextSampleBuffer()
                    isAtEnd = sample == nil
                    if sample?.imageBuffer != nil { last = sample }
                }
            }
            // The reader leaves out damaged frames without an error.
            guard reader.status == .completed, let last, let picture = last.imageBuffer,
                  CMTimeAbsoluteValue(last.presentationTimeStamp - start) <= KeyframeScanner.roundingGap
            else { return nil }
            var image: CGImage?
            VTCreateCGImageFromCVPixelBuffer(picture, options: nil, imageOut: &image)
            return image
        }
    }
}
