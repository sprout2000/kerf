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
            guard let start = frame.start, let decodingStart = frame.decodingStart, decodingStart < start,
                  let image = try? await image(of: asset, ofFrameAt: start, readingFrom: decodingStart)
            else { throw error }
            return image
        }
    }

    /// Decodes everything from `decodingStart` up to the frame that appears at `start`. Nil if that one has no picture.
    private static func image(of asset: AVAsset, ofFrameAt start: CMTime,
                              readingFrom decodingStart: CMTime) async throws -> CGImage? {
        guard let track = try await MediaSummary.shownVideoTracks(in: asset.load(.tracks)).first else { return nil }
        // Rotates the picture and applies the shape of the pixels, like the generator.
        let composition = try await AVMutableVideoComposition.videoComposition(withPropertiesOf: asset)
        // With several video tracks, the pictures would come at a constant rate otherwise.
        composition.sourceTrackIDForFrameTiming = track.trackID
        nonisolated(unsafe) let videoComposition = composition

        return try await BlockingIO.run { isCancelled in
            let reader = try AVAssetReader(asset: asset)
            let output = AVAssetReaderVideoCompositionOutput(
                videoTracks: [track],
                videoSettings: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA])
            output.videoComposition = videoComposition
            guard reader.canAdd(output) else { return nil }
            reader.add(output)
            reader.timeRange = CMTimeRange(start: decodingStart, end: start + KeyframeScanner.roundingGap)
            guard reader.startReading() else { return nil }
            defer { reader.cancelReading() }
            var last: CMSampleBuffer?
            while !isCancelled(), let sample = output.copyNextSampleBuffer() {
                if sample.imageBuffer != nil { last = sample }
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
