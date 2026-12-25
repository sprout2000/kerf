import AppKit
import AVFoundation
import CoreVideo
import Foundation
import os
import SwiftUI
import Testing
@testable import Kerf

enum TestSupportError: Error {
    case writerFailed(Error?)
    case noPixelBuffer
}

@MainActor
func wait(for what: Comment, until condition: () -> Bool) async throws {
    for _ in 0..<250 where !condition() {
        try await Task.sleep(nanoseconds: 20_000_000)
    }
    try #require(condition(), what)
}

/// A window with a SwiftUI view, not on screen yet. Close it at the end of the test.
@MainActor
func makeWindow(showing view: some View, width: CGFloat, height: CGFloat) -> (window: NSWindow, view: NSView) {
    let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: width, height: height),
                          styleMask: [.borderless], backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    let hosting = NSHostingView(rootView: view)
    window.contentView = hosting
    return (window, hosting)
}

/// All views inside `view`, at any depth.
@MainActor
func subviews(under view: NSView) -> [NSView] {
    view.subviews.flatMap { [$0] + subviews(under: $0) }
}

/// Runs `hdiutil`, whose disk images stand in for external disks.
func hdiutil(_ arguments: String...) throws {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/hdiutil")
    process.arguments = arguments
    process.standardOutput = FileHandle.nullDevice
    let errors = Pipe()
    process.standardError = errors
    try process.run()
    let message = String(decoding: errors.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
    process.waitUntilExit()
    try #require(process.terminationStatus == 0, "hdiutil \(arguments.joined(separator: " ")): \(message)")
}

/// Creates a disk image to use with `hdiutil`.
func makeDisk(_ name: String, in folder: URL) throws -> URL {
    let image = folder.appendingPathComponent(name + ".dmg")
    try hdiutil("create", "-size", "10m", "-fs", "HFS+", "-volname", "KerfTest", image.path)
    return image
}

/// Creates small H.264 test videos on disk.
enum TestVideo {
    /// Writes a 64×64 QuickTime movie, H.264 by default, with a keyframe at least every
    /// `keyframeInterval` frames and returns its URL in the temporary directory.
    /// `frameTimes` gives each frame its own start, in units of 1/600 s, instead of a fixed rate.
    static func make(seconds: Double = 2,
                     keyframeInterval: Int = 15,
                     frameDuration: CMTime = CMTime(value: 1, timescale: 30),
                     frameTimes: [Int64]? = nil,
                     withTimecode: Bool = false,
                     withChapters: Bool = false,
                     codec: AVVideoCodecType = .h264) async throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("kerf-test-\(UUID().uuidString)")
            .appendingPathExtension("mov")
        let writer = try AVAssetWriter(outputURL: url, fileType: .mov)

        var settings: [String: Any] = [
            AVVideoCodecKey: codec,
            AVVideoWidthKey: 64,
            AVVideoHeightKey: 64,
            AVVideoCompressionPropertiesKey: [
                AVVideoMaxKeyFrameIntervalKey: keyframeInterval,
                AVVideoExpectedSourceFrameRateKey: Int((1 / frameDuration.seconds).rounded()),
                AVVideoAllowFrameReorderingKey: frameTimes != nil,
            ] as [String: Any],
        ]
        // ProRes has only keyframes and refuses these settings.
        if codec != .h264 { settings[AVVideoCompressionPropertiesKey] = nil }
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: settings)
        input.expectsMediaDataInRealTime = false
        input.mediaTimeScale = frameTimes == nil ? frameDuration.timescale : 600
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: input,
            sourcePixelBufferAttributes: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey as String: 64,
                kCVPixelBufferHeightKey as String: 64,
            ])
        writer.add(input)
        let timecode = withTimecode ? try timecodeTrack(seconds: seconds) : nil
        if let timecode {
            writer.add(timecode.input)
            input.addTrackAssociation(withTrackOf: timecode.input, type: AVAssetTrack.AssociationType.timecode.rawValue)
        }
        let chapters = withChapters ? try chapterTrack(seconds: seconds) : nil
        if let chapters {
            writer.add(chapters.input)
            input.addTrackAssociation(withTrackOf: chapters.input, type: AVAssetTrack.AssociationType.chapterList.rawValue)
        }
        guard writer.startWriting() else { throw TestSupportError.writerFailed(writer.error) }
        writer.startSession(atSourceTime: .zero)
        for track in [timecode, chapters].compactMap({ $0 }) {
            track.input.append(track.sample)
            track.input.markAsFinished()
        }

        let frameCount = frameTimes?.count ?? Int(seconds / frameDuration.seconds)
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

            let time = frameTimes.map { CMTime(value: $0[frame], timescale: 600) }
                ?? CMTimeMultiply(frameDuration, multiplier: Int32(frame))
            adaptor.append(pixelBuffer, withPresentationTime: time)
        }
        input.markAsFinished()
        if frameTimes != nil { writer.endSession(atSourceTime: CMTime(seconds: seconds, preferredTimescale: 600)) }
        await writer.finishWriting()
        guard writer.status == .completed else { throw TestSupportError.writerFailed(writer.error) }
        return url
    }

    /// A timecode track with one sample, starting at 01:00:00:00, that covers the whole video.
    private static func timecodeTrack(seconds: Double) throws -> (input: AVAssetWriterInput, sample: CMSampleBuffer) {
        let format = try CMTimeCodeFormatDescription(timeCodeFormatType: .timeCode32,
                                                     frameDuration: CMTime(value: 1, timescale: 30),
                                                     frameQuanta: 30, flags: .twentyFourHourMax)
        let frame = withUnsafeBytes(of: Int32(108_000).bigEndian) { Array($0) }
        return (AVAssetWriterInput(mediaType: .timecode, outputSettings: nil, sourceFormatHint: format),
                try singleSample(frame, format: format, seconds: seconds))
    }

    /// A text track with one chapter that covers the whole video.
    private static func chapterTrack(seconds: Double) throws -> (input: AVAssetWriterInput, sample: CMSampleBuffer) {
        // A QuickTime text sample description: size, type, 6 reserved bytes, data reference 1, and
        // 43 bytes of styles, for which 0 will do.
        let description: [UInt8] = [0, 0, 0, 59] + Array("text".utf8) + [0, 0, 0, 0, 0, 0, 0, 1]
            + [UInt8](repeating: 0, count: 43)
        var created: CMFormatDescription?
        CMTextFormatDescriptionCreateFromBigEndianTextDescriptionData(
            allocator: nil, bigEndianTextDescriptionData: description, size: description.count, flavor: nil,
            mediaType: kCMMediaType_Text, formatDescriptionOut: &created)
        guard let format = created else { throw TestSupportError.writerFailed(nil) }
        let input = AVAssetWriterInput(mediaType: .text, outputSettings: nil, sourceFormatHint: format)
        input.languageCode = "eng"
        input.marksOutputTrackAsEnabled = false
        // The length of the title, then the title.
        let title: [UInt8] = [0, 5] + Array("Intro".utf8)
        return (input, try singleSample(title, format: format, seconds: seconds))
    }

    /// A sample that covers the whole video.
    private static func singleSample(_ data: [UInt8], format: CMFormatDescription,
                                     seconds: Double) throws -> CMSampleBuffer {
        let block = try CMBlockBuffer(length: data.count, flags: .assureMemoryNow)
        try data.withUnsafeBytes { try block.replaceDataBytes(with: $0) }
        let timing = CMSampleTimingInfo(duration: CMTime(seconds: seconds, preferredTimescale: 600),
                                        presentationTimeStamp: .zero, decodeTimeStamp: .invalid)
        return try CMSampleBuffer(dataBuffer: block, formatDescription: format, numSamples: 1,
                                  sampleTimings: [timing], sampleSizes: [data.count])
    }

    static func metadataItem(_ identifier: AVMetadataIdentifier, _ value: String) -> AVMetadataItem {
        let item = AVMutableMetadataItem()
        item.identifier = identifier
        item.dataType = kCMMetadataBaseDataType_UTF8 as String
        item.value = value as NSString
        return item
    }

    /// Adds metadata and a disabled alternate track, as cameras and editors may.
    static func addExtras(to url: URL, creationDate: String) async throws {
        let movie = AVMutableMovie(url: url)
        movie.metadata = [metadataItem(.quickTimeMetadataCreationDate, creationDate)]

        guard let video = try await movie.loadTracks(withMediaType: .video).first,
              let alternate = movie.addMutableTrack(withMediaType: .video, copySettingsFrom: video)
        else { throw TestSupportError.writerFailed(nil) }
        try alternate.insertTimeRange(try await video.load(.timeRange), of: video, at: .zero, copySampleData: false)
        alternate.isEnabled = false
        alternate.languageCode = "jpn"
        try movie.writeHeader(to: url, fileType: .mov, options: .addMovieHeaderToDestination)
    }

    /// Writes a movie with the first track of the given type from each source.
    static func combine(_ sources: [(url: URL, type: AVMediaType)], to output: URL,
                        configure: (Int, AVMutableCompositionTrack) -> Void) async throws {
        let composition = AVMutableComposition()
        // Tracks don't keep their asset alive, and the export still needs them all.
        let assets = sources.map { AVURLAsset(url: $0.url) }
        for (i, asset) in assets.enumerated() {
            let type = sources[i].type
            guard let track = try await asset.loadTracks(withMediaType: type).first,
                  let target = composition.addMutableTrack(withMediaType: type,
                                                           preferredTrackID: kCMPersistentTrackID_Invalid)
            else { throw TestSupportError.writerFailed(nil) }
            try target.insertTimeRange(try await track.load(.timeRange), of: track, at: .zero)
            configure(i, target)
        }
        try await Exporter.export(asset: composition, timeRange: nil, to: output, fileType: .mov) { _ in }
        withExtendedLifetime(assets) {}
    }

    /// Writes one second of silence.
    static func writeSilence(to url: URL) throws {
        guard let format = AVAudioFormat(standardFormatWithSampleRate: 44_100, channels: 1),
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 44_100)
        else { throw TestSupportError.writerFailed(nil) }
        buffer.frameLength = 44_100
        try AVAudioFile(forWriting: url, settings: format.settings).write(from: buffer)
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

    /// Exports to an MP4 file in `folder` that starts with its header, so that it can still be
    /// opened after `keepFrames` has removed its last frames.
    static func exportWithHeaderFirst(_ asset: AVAsset, in folder: URL) async throws -> URL {
        let output = folder.appendingPathComponent("header-first.mp4")
        let session = try #require(AVAssetExportSession(asset: asset, presetName: AVAssetExportPresetPassthrough))
        session.outputURL = output
        session.outputFileType = .mp4
        session.shouldOptimizeForNetworkUse = true
        await session.export()
        try #require(session.status == .completed)
        return output
    }

    /// Cuts the file off after this part of its frames, as if a download had stopped early.
    static func keepFrames(_ kept: Double, of video: URL) throws {
        let data = try Data(contentsOf: video)
        let header = try #require(data.range(of: Data("moov".utf8)))
        let frames = try #require(data.range(of: Data("mdat".utf8), in: header.upperBound..<data.endIndex))
        let end = frames.upperBound + Int(Double(data.endIndex - frames.upperBound) * kept)
        try data[..<end].write(to: video)
    }

    /// A complete AVI file. AVAssetWriter can't make these, so this puts JPEG images into one.
    static func makeAVI(frames: Int, in folder: URL) throws -> URL {
        func bytes(_ values: [UInt32]) -> Data {
            var data = Data()
            for value in values { withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) } }
            return data
        }
        func chunk(_ id: String, _ parts: Data...) -> Data {
            let content = Data(parts.joined())
            return Data(id.utf8) + bytes([UInt32(content.count)]) + content + Data(count: content.count % 2)
        }

        let bitmap = try #require(NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: 160, pixelsHigh: 120, bitsPerSample: 8, samplesPerPixel: 3,
            hasAlpha: false, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        let image = chunk("00dc", try #require(bitmap.representation(using: .jpeg, properties: [:])))
        var images = Data("movi".utf8), index = Data()
        for _ in 0..<frames {
            index += Data("00dc".utf8)
            index += bytes([0x10, UInt32(images.count), UInt32(image.count - 8)])
            images += image
        }
        let count = UInt32(frames)
        let header = bytes([33_333, 0, 0, 0x10, count, 0, 1, 0, 160, 120, 0, 0, 0, 0])
        // 30 frames per second.
        var stream = Data("vidsMJPG".utf8)
        stream += bytes([0, 0, 0, 1, 30, 0, count, 0, .max, 0, 0, 160 | 120 << 16])
        var format = bytes([40, 160, 120, 1 | 24 << 16])
        format += Data("MJPG".utf8)
        format += bytes([160 * 120 * 3, 0, 0, 0, 0])
        let streamHeaders = chunk("LIST", Data("strl".utf8), chunk("strh", stream), chunk("strf", format))
        let headers = chunk("LIST", Data("hdrl".utf8), chunk("avih", header), streamHeaders)
        let url = folder.appendingPathComponent("complete.avi")
        try chunk("RIFF", Data("AVI ".utf8), headers, chunk("LIST", images), chunk("idx1", index)).write(to: url)
        return url
    }

    /// A file that is named like a video but can't be opened.
    static func makeDamaged() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("kerf-test-\(UUID().uuidString).mp4")
        try Data("not a video".utf8).write(to: url)
        return url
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

/// Acts like a network volume that lost its connection.
final class StuckVolume: Sendable {
    private let semaphore = DispatchSemaphore(value: 0)
    private let state = OSAllocatedUnfairLock(initialState: (wasAsked: false, hasAnswered: false))
    var wasAsked: Bool { state.withLock { $0.wasAsked } }
    var hasAnswered: Bool { state.withLock { $0.hasAnswered } }

    /// Answers in the end, so that a frozen app fails its test instead of hanging it.
    func block() {
        state.withLock { $0.wasAsked = true }
        _ = semaphore.wait(timeout: .now() + 3)
        state.withLock { $0.hasAnswered = true }
    }

    func release() { semaphore.signal() }
}
