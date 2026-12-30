@preconcurrency import AVFoundation
import VideoToolbox

/// The picture of a single frame, as it's shown.
enum SnapshotReader {
    /// `start` finds an earlier time from which the frame can be reached; see `FrameStepper.exportableStart`.
    static func image(of asset: AVAsset, at time: CMTime, isolation: isolated (any Actor)? = #isolation,
                      from start: () -> CMTime?) async throws -> CGImage {
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
        do {
            return try await generator.image(at: time).image
        } catch {
            // The generator starts to decode at the keyframe that some frames of HEVC videos with open GOPs are
            // stored after. But they also need the GOP before.
            guard let start = start(), start < time,
                  let image = try? await image(of: asset, at: time, readingFrom: start) else { throw error }
            return image
        }
    }

    /// Decodes everything from `start` on. Nil if there's no picture.
    private static func image(of asset: AVAsset, at time: CMTime, readingFrom start: CMTime) async throws -> CGImage? {
        guard let track = try await MediaSummary.shownVideoTracks(in: asset.load(.tracks)).first else { return nil }
        // Rotates the picture and applies the shape of the pixels, like the generator.
        let videoComposition = try await AVVideoComposition.videoComposition(withPropertiesOf: asset)

        return try await BlockingIO.run { isCancelled in
            let reader = try AVAssetReader(asset: asset)
            let output = AVAssetReaderVideoCompositionOutput(
                videoTracks: [track],
                videoSettings: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA])
            output.videoComposition = videoComposition
            guard reader.canAdd(output) else { return nil }
            reader.add(output)
            let latest = time + KeyframeScanner.roundingGap
            reader.timeRange = CMTimeRange(start: start, end: latest)
            guard reader.startReading() else { return nil }
            defer { reader.cancelReading() }
            var picture: CVPixelBuffer?
            while !isCancelled(), let sample = output.copyNextSampleBuffer() {
                if sample.presentationTimeStamp <= latest, let next = sample.imageBuffer { picture = next }
            }
            guard reader.status == .completed, let picture else { return nil }
            var image: CGImage?
            VTCreateCGImageFromCVPixelBuffer(picture, options: nil, imageOut: &image)
            return image
        }
    }
}
