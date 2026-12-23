import AVFoundation
import CoreVideo
import Foundation

enum TestSupportError: Error {
    case writerFailed(Error?)
    case noPixelBuffer
}

/// Creates small H.264 test videos on disk.
enum TestVideo {
    /// Writes a 64×64 H.264 QuickTime movie with a keyframe at least every
    /// `keyframeInterval` frames and returns its URL in the temporary directory.
    static func make(seconds: Double = 2,
                     keyframeInterval: Int = 15,
                     frameDuration: CMTime = CMTime(value: 1, timescale: 30),
                     withTimecode: Bool = false) async throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("kerf-test-\(UUID().uuidString)")
            .appendingPathExtension("mov")
        let writer = try AVAssetWriter(outputURL: url, fileType: .mov)

        let settings: [String: Any] = [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: 64,
            AVVideoHeightKey: 64,
            AVVideoCompressionPropertiesKey: [
                AVVideoMaxKeyFrameIntervalKey: keyframeInterval,
                AVVideoExpectedSourceFrameRateKey: Int((1 / frameDuration.seconds).rounded()),
                AVVideoAllowFrameReorderingKey: false,
            ] as [String: Any],
        ]
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: settings)
        input.expectsMediaDataInRealTime = false
        input.mediaTimeScale = frameDuration.timescale
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: input,
            sourcePixelBufferAttributes: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey as String: 64,
                kCVPixelBufferHeightKey as String: 64,
            ])
        writer.add(input)
        let timecode = withTimecode ? try timecodeSample(seconds: seconds) : nil
        let timecodeInput = AVAssetWriterInput(mediaType: .timecode, outputSettings: nil,
                                               sourceFormatHint: timecode?.formatDescription)
        if timecode != nil {
            writer.add(timecodeInput)
            input.addTrackAssociation(withTrackOf: timecodeInput, type: AVAssetTrack.AssociationType.timecode.rawValue)
        }
        guard writer.startWriting() else { throw TestSupportError.writerFailed(writer.error) }
        writer.startSession(atSourceTime: .zero)
        if let timecode {
            timecodeInput.append(timecode)
            timecodeInput.markAsFinished()
        }

        let frameCount = Int(seconds / frameDuration.seconds)
        for frame in 0..<frameCount {
            while !input.isReadyForMoreMediaData {
                try await Task.sleep(nanoseconds: 1_000_000)
            }
            guard let pool = adaptor.pixelBufferPool else { throw TestSupportError.noPixelBuffer }
            var pixelBuffer: CVPixelBuffer?
            CVPixelBufferPoolCreatePixelBuffer(nil, pool, &pixelBuffer)
            guard let pixelBuffer else { throw TestSupportError.noPixelBuffer }

            // A different gray level per frame so frames are distinguishable.
            CVPixelBufferLockBaseAddress(pixelBuffer, [])
            if let base = CVPixelBufferGetBaseAddress(pixelBuffer) {
                memset(base, Int32((frame * 4) % 256), CVPixelBufferGetDataSize(pixelBuffer))
            }
            CVPixelBufferUnlockBaseAddress(pixelBuffer, [])

            adaptor.append(pixelBuffer, withPresentationTime: CMTimeMultiply(frameDuration, multiplier: Int32(frame)))
        }
        input.markAsFinished()
        await writer.finishWriting()
        guard writer.status == .completed else { throw TestSupportError.writerFailed(writer.error) }
        return url
    }

    /// One timecode sample starting at 01:00:00:00 that covers the whole video.
    private static func timecodeSample(seconds: Double) throws -> CMSampleBuffer {
        var format: CMTimeCodeFormatDescription?
        CMTimeCodeFormatDescriptionCreate(allocator: nil, timeCodeFormatType: kCMTimeCodeFormatType_TimeCode32,
                                          frameDuration: CMTime(value: 1, timescale: 30), frameQuanta: 30,
                                          flags: kCMTimeCodeFlag_24HourMax, extensions: nil,
                                          formatDescriptionOut: &format)
        let block = try CMBlockBuffer(length: 4, flags: .assureMemoryNow)
        try withUnsafeBytes(of: Int32(108_000).bigEndian) { try block.replaceDataBytes(with: $0) }
        let timing = CMSampleTimingInfo(duration: CMTime(seconds: seconds, preferredTimescale: 600),
                                        presentationTimeStamp: .zero, decodeTimeStamp: .invalid)
        return try CMSampleBuffer(dataBuffer: block, formatDescription: format, numSamples: 1,
                                  sampleTimings: [timing], sampleSizes: [4])
    }

    /// Adds metadata and a disabled alternate track, as cameras and editors may.
    static func addExtras(to url: URL, creationDate: String) async throws {
        let movie = AVMutableMovie(url: url)
        let item = AVMutableMetadataItem()
        item.identifier = .quickTimeMetadataCreationDate
        item.dataType = kCMMetadataBaseDataType_UTF8 as String
        item.value = creationDate as NSString
        movie.metadata = [item]

        guard let video = try await movie.loadTracks(withMediaType: .video).first,
              let alternate = movie.addMutableTrack(withMediaType: .video, copySettingsFrom: video)
        else { throw TestSupportError.writerFailed(nil) }
        try alternate.insertTimeRange(try await video.load(.timeRange), of: video, at: .zero, copySampleData: false)
        alternate.isEnabled = false
        alternate.languageCode = "jpn"
        try movie.writeHeader(to: url, fileType: .mov, options: .addMovieHeaderToDestination)
    }

    static func duration(of url: URL) async throws -> Double {
        try await AVURLAsset(url: url).load(.duration).seconds
    }

    static func videoCodec(of url: URL) async throws -> FourCharCode? {
        guard let track = try await AVURLAsset(url: url).loadTracks(withMediaType: .video).first,
              let format = try await track.load(.formatDescriptions).first
        else { return nil }
        return CMFormatDescriptionGetMediaSubType(format)
    }

    /// The decoded gray level (0–255) of the frame shown at `time`. Each test-video frame
    /// has its own gray, so comparing levels tells which source frame is displayed.
    /// Compare against the source's decoded frames: encoding shifts the written values.
    static func grayLevel(of url: URL, at time: CMTime = .zero) async throws -> Int {
        let generator = AVAssetImageGenerator(asset: AVURLAsset(url: url))
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
        let (image, _) = try await generator.image(at: time)

        var pixel: [UInt8] = [0, 0, 0, 0]
        let drawn = pixel.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(data: buffer.baseAddress, width: 1, height: 1,
                                          bitsPerComponent: 8, bytesPerRow: 4,
                                          space: CGColorSpaceCreateDeviceRGB(),
                                          bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
            else { return false }
            context.interpolationQuality = .none
            context.draw(image, in: CGRect(x: 0, y: 0, width: 1, height: 1))
            return true
        }
        guard drawn else { throw TestSupportError.noPixelBuffer }
        return Int(pixel[0])
    }

    static func makeTemporaryFolder() throws -> URL {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("kerf-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }
}

func isApproximately(_ a: Double, _ b: Double, tolerance: Double = 0.01) -> Bool {
    abs(a - b) <= tolerance
}

func range(_ start: Double, _ end: Double) -> CMTimeRange {
    CMTimeRange(start: CMTime(seconds: start, preferredTimescale: 600),
                end: CMTime(seconds: end, preferredTimescale: 600))
}
