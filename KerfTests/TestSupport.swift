import AVFoundation
import CoreVideo
import Foundation
import os
import SwiftUI
import Testing
import VideoToolbox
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
    // SwiftUI only makes its accessibility elements if something uses them, and on GitHub Actions nothing does.
    // VoiceOver sets this attribute, too. The method is deprecated, but nothing replaces it.
    NSApp.perform(NSSelectorFromString("accessibilitySetValue:forAttribute:"), with: true as NSNumber,
                  with: "AXEnhancedUserInterface" as NSString)
    let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: width, height: height),
                          styleMask: [.borderless], backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    let hosting = NSHostingView(rootView: view)
    window.contentView = hosting
    return (window, hosting)
}

@MainActor
func mouseEvent(_ type: NSEvent.EventType, at location: CGPoint, in window: NSWindow,
                modifiers: NSEvent.ModifierFlags = []) throws -> NSEvent {
    try #require(NSEvent.mouseEvent(
        with: type, location: location, modifierFlags: modifiers, timestamp: ProcessInfo.processInfo.systemUptime,
        windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
}

/// SwiftUI's elements don't declare the accessibility protocols, only their methods, and not all have each.
@MainActor
func accessibilityDescendants(of element: NSObject) -> [NSObject] {
    guard element.responds(to: #selector(NSAccessibilityProtocol.accessibilityChildren)) else { return [] }
    return (element.value(forKey: "accessibilityChildren") as? [NSObject] ?? [])
        .flatMap { [$0] + accessibilityDescendants(of: $0) }
}

/// The labels and values that VoiceOver reads inside `view`.
@MainActor
func accessibilityTexts(in view: NSView) -> [String] {
    accessibilityDescendants(of: view).flatMap { element in
        ["accessibilityLabel", "accessibilityValue"].compactMap { key in
            guard element.responds(to: Selector((key))) else { return nil }
            return element.value(forKey: key) as? String
        }
    }.filter { !$0.isEmpty }
}

/// All views inside `view`, at any depth.
@MainActor
func subviews(under view: NSView) -> [NSView] {
    view.subviews.flatMap { [$0] + subviews(under: $0) }
}

/// Runs `hdiutil`, whose disk images stand in for external disks.
func hdiutil(_ arguments: String...) throws {
    try run("/usr/bin/hdiutil", arguments)
}

func run(_ tool: String, _ arguments: [String]) throws {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: tool)
    process.arguments = arguments
    process.standardOutput = FileHandle.nullDevice
    let errors = Pipe()
    process.standardError = errors
    try process.run()
    let message = String(decoding: errors.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
    process.waitUntilExit()
    try #require(process.terminationStatus == 0, "\(tool) \(arguments.joined(separator: " ")): \(message)")
}

/// Creates a disk image to use with `hdiutil`.
func makeDisk(_ name: String, named volumeName: String = "KerfTest", in folder: URL) throws -> URL {
    let image = folder.appendingPathComponent(name + ".dmg")
    try hdiutil("create", "-size", "10m", "-fs", "HFS+", "-volname", volumeName, image.path)
    return image
}

/// A disk with a folder that files can only be added to, as some shared ones, and no other place for work folders.
/// Not on the main thread.
func attachDiskWithoutRemoval(at volume: URL, in folder: URL) throws -> URL {
    try hdiutil("attach", makeDisk("disk", in: folder).path, "-nobrowse", "-owners", "on", "-mountpoint", volume.path)
    let place = volume.appendingPathComponent(".TemporaryItems")
    try? FileManager.default.removeItem(at: place)
    try Data().write(to: place)
    let exports = volume.appendingPathComponent("Exports")
    try FileManager.default.createDirectory(at: exports, withIntermediateDirectories: false)
    try run("/bin/chmod", ["+a", "everyone deny delete_child", exports.path])
    try run("/bin/chmod", ["+a", "everyone deny delete,directory_inherit,only_inherit", exports.path])
    return exports
}

/// Two disks that take the same place, each with an `exports` folder. Not on the main thread.
final class SwappableDisks: Sendable {
    let chosen, other: URL
    let exports: URL
    private let folder, volume: URL

    init() throws {
        folder = try TestVideo.makeTemporaryFolder()
        volume = folder.appendingPathComponent("volume")
        exports = volume.appendingPathComponent("exports", isDirectory: true)
        chosen = try makeDisk("chosen", in: folder)
        other = try makeDisk("other", in: folder)
    }

    func attach(_ disk: URL) throws {
        if FileManager.default.fileExists(atPath: exports.path) { try hdiutil("detach", volume.path, "-force") }
        try hdiutil("attach", disk.path, "-nobrowse", "-mountpoint", volume.path)
        try FileManager.default.createDirectory(at: exports, withIntermediateDirectories: true)
    }

    func exportedFiles() throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: exports.path)
    }

    func remove() {
        if FileManager.default.fileExists(atPath: volume.path) { try? hdiutil("detach", volume.path, "-force") }
        try? FileManager.default.removeItem(at: folder)
    }
}

/// A disk that moves when it's renamed, as only those in /Volumes do.
struct RenamableDisk {
    let old: URL, new: URL
    let image: URL
    private let folder: URL

    init() throws {
        let id = UUID().uuidString.prefix(8)
        let volumes = URL(fileURLWithPath: "/Volumes")
        old = volumes.appendingPathComponent("Kerf \(id)", isDirectory: true)
        new = volumes.appendingPathComponent("Kerf \(id) ビデオ", isDirectory: true)
        folder = try TestVideo.makeTemporaryFolder()
        image = try makeDisk("disk", named: old.lastPathComponent, in: folder)
        try hdiutil("attach", image.path, "-nobrowse")
    }

    /// Only the first call does. Waits until it's done.
    func rename() {
        guard FileManager.default.fileExists(atPath: old.path) else { return }
        do {
            try run("/usr/sbin/diskutil", ["rename", old.path, new.lastPathComponent])
        } catch {
            Issue.record(error)
        }
    }

    func remove() {
        for url in [old, new] where FileManager.default.fileExists(atPath: url.path) {
            try? hdiutil("detach", url.path, "-force")
        }
        try? FileManager.default.removeItem(at: folder)
    }
}

/// Creates small H.264 test videos on disk.
enum TestVideo {
    /// A screen recording where nothing changes for four seconds. Cuts there have the
    /// same frame on both sides.
    static func makeStill(framesBeforeCut: Int64 = 20, codec: AVVideoCodecType = .h264,
                          keepsFrameOrder: Bool = true) async throws -> URL {
        let next = (framesBeforeCut - 1) * 20 + 2400
        let times = (0..<framesBeforeCut).map { $0 * 20 } + (0..<20).map { next + $0 * 20 }
        return try await make(seconds: 5.3, frameTimes: times, keepsFrameOrder: keepsFrameOrder,
                              codec: codec)
    }

    /// Writes a QuickTime movie, 64×64, H.264 by default, with a keyframe at least every
    /// `keyframeInterval` frames and returns its URL in the temporary directory.
    /// `frameTimes` gives each frame its own start, in units of 1/600 s, instead of a fixed rate. Such
    /// frames may be stored in another order unless `keepsFrameOrder`.
    static func make(seconds: Double = 2,
                     keyframeInterval: Int = 15,
                     frameDuration: CMTime = CMTime(value: 1, timescale: 30),
                     frameTimes: [Int64]? = nil,
                     keepsFrameOrder: Bool = false,
                     withOpenGOPs: Bool = false,
                     withTimecode: Bool = false,
                     withChapters: Bool = false,
                     withSubtitles: Bool = false,
                     codec: AVVideoCodecType = .h264,
                     profile: String? = nil,
                     width: Int = 64) async throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("kerf-test-\(UUID().uuidString)")
            .appendingPathExtension("mov")
        let writer = try AVAssetWriter(outputURL: url, fileType: .mov)

        var compression: [String: Any] = [
            AVVideoMaxKeyFrameIntervalKey: keyframeInterval,
            AVVideoExpectedSourceFrameRateKey: Int((1 / frameDuration.seconds).rounded()),
            AVVideoAllowFrameReorderingKey: frameTimes != nil && !keepsFrameOrder,
        ]
        if let profile { compression[AVVideoProfileLevelKey] = profile }
        if withOpenGOPs { compression[kVTCompressionPropertyKey_AllowOpenGOP as String] = true }
        var settings: [String: Any] = [AVVideoCodecKey: codec, AVVideoWidthKey: width, AVVideoHeightKey: 64]
        // ProRes has only keyframes and refuses these settings.
        if [.h264, .hevc].contains(codec) { settings[AVVideoCompressionPropertiesKey] = compression }
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: settings)
        input.expectsMediaDataInRealTime = false
        input.mediaTimeScale = frameTimes == nil ? frameDuration.timescale : 600
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: input,
            sourcePixelBufferAttributes: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey as String: width,
                kCVPixelBufferHeightKey as String: 64,
            ])
        writer.add(input)
        let timecode = withTimecode ? try timecodeTrack(seconds: seconds) : nil
        if let timecode {
            writer.add(timecode.input)
            input.addTrackAssociation(withTrackOf: timecode.input, type: AVAssetTrack.AssociationType.timecode.rawValue)
        }
        let chapters = withChapters ? try textTrack(seconds: seconds) : nil
        if let chapters {
            writer.add(chapters.input)
            input.addTrackAssociation(withTrackOf: chapters.input, type: AVAssetTrack.AssociationType.chapterList.rawValue)
        }
        // Only the association makes the difference.
        let subtitles = withSubtitles ? try textTrack(seconds: seconds) : nil
        if let subtitles { writer.add(subtitles.input) }
        guard writer.startWriting() else { throw TestSupportError.writerFailed(writer.error) }
        writer.startSession(atSourceTime: .zero)
        for track in [timecode, chapters, subtitles].compactMap({ $0 }) {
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

    /// A text track with one text, such as a chapter title, that covers the whole video.
    private static func textTrack(seconds: Double) throws -> (input: AVAssetWriterInput, sample: CMSampleBuffer) {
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

    /// A sample that covers the whole video, or this part of it.
    private static func singleSample(_ data: [UInt8], format: CMFormatDescription, start: CMTime = .zero,
                                     seconds: Double) throws -> CMSampleBuffer {
        let block = try CMBlockBuffer(length: data.count, flags: .assureMemoryNow)
        try data.withUnsafeBytes { try block.replaceDataBytes(with: $0) }
        let timing = CMSampleTimingInfo(duration: CMTime(seconds: seconds, preferredTimescale: 600),
                                        presentationTimeStamp: start, decodeTimeStamp: .invalid)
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

    /// Changes when the file was made, according to its header.
    static func setHeaderDate(of video: URL, to date: Date) throws {
        var data = try Data(contentsOf: video)
        let header = try #require(data.range(of: Data("mvhd".utf8), options: .backwards)).upperBound
        // Version 0 has 32 bits for a date, in seconds since 1904.
        try #require(data[header] == 0)
        let seconds = UInt32(date.timeIntervalSince1970) + 2_082_844_800
        data.replaceSubrange(header + 4..<header + 8, with: Data(bigEndian: seconds))
        try data.write(to: video)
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

    /// Makes the second video track of a MOV file the pictures of the chapters of the first track with this type.
    static func makeChapterPictures(of type: AVMediaType = .video, in video: URL) async throws {
        let movie = AVMutableMovie(url: video)
        let first = try #require(try await movie.loadTracks(withMediaType: type).first)
        let pictures = try #require(try await movie.loadTracks(withMediaType: .video).last)
        try #require(first != pictures)
        first.addTrackAssociation(to: pictures, type: .chapterList)
        try movie.writeHeader(to: video, fileType: .mov, options: .addMovieHeaderToDestination)
    }

    /// Writes a movie with the first track of the given type from each source.
    static func combine(_ sources: [(url: URL, type: AVMediaType)], to output: URL,
                        configure: @Sendable (Int, AVMutableCompositionTrack) -> Void) async throws {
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

    /// An HEVC video of 3 s in which some frames are stored after a keyframe and shown before it. All keyframes
    /// but the first are marked as partial.
    static func makeWithPartialKeyframes(in folder: URL) async throws -> URL {
        let original = try await make(seconds: 3, frameTimes: (0..<90).map { $0 * 20 }, codec: .hevc)
        defer { try? FileManager.default.removeItem(at: original) }
        let samples = try await samples(of: original, .video)
        let keyframes = markKeyframesAsPartial(samples)
        try #require(keyframes.count >= 3)
        try #require(keyframes.contains { index in
            samples[index...].contains { $0.presentationTimeStamp < samples[index].presentationTimeStamp }
        })
        let url = folder.appendingPathComponent("partial.mov")
        try await write(samples, to: url)
        return url
    }

    /// All but the first. Returns their indices.
    @discardableResult
    static func markKeyframesAsPartial(_ samples: [CMSampleBuffer]) -> [Int] {
        let keyframes = samples.indices.dropFirst().filter {
            !(samples[$0].sampleAttachments[0][.notSync] as? Bool ?? false)
        }
        for index in keyframes {
            samples[index].sampleAttachments[0][.notSync] = true
            samples[index].sampleAttachments[0][.partialSync] = true
        }
        return keyframes
    }

    /// Each frame has another gray, at 30 fps.
    static func uncompressedSamples(count: Int) throws -> [CMSampleBuffer] {
        let format = try CMFormatDescription(videoCodecType: .init(rawValue: kCMVideoCodecType_422YpCbCr8),
                                             width: 64, height: 64)
        return try (0..<count).map { index in
            try singleSample([UInt8](repeating: UInt8(index + 1), count: 64 * 64 * 2), format: format,
                             start: CMTime(value: Int64(index), timescale: 30), seconds: 1.0 / 30)
        }
    }

    /// Writes compressed frames as they are, in groups of `groupDuration` if it's given.
    static func write(_ samples: [CMSampleBuffer], to url: URL, groupDuration: CMTime? = nil) async throws {
        let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: nil,
                                       sourceFormatHint: samples[0].formatDescription)
        if let groupDuration { input.preferredMediaChunkDuration = groupDuration }
        writer.add(input)
        guard writer.startWriting() else { throw TestSupportError.writerFailed(writer.error) }
        writer.startSession(atSourceTime: .zero)
        for sample in samples {
            while !input.isReadyForMoreMediaData { try await Task.sleep(for: .milliseconds(1)) }
            input.append(sample)
        }
        input.markAsFinished()
        await writer.finishWriting()
        guard writer.status == .completed else { throw TestSupportError.writerFailed(writer.error) }
    }

    /// Makes the file end before the group of frames, or of sound in another track, that `pick` returns for the number of groups.
    static func moveFramesPastTheEnd(of video: URL, track: Int = 0, pick: (Int) -> Int) throws {
        var data = try Data(contentsOf: video)
        // The locations of the groups of frames, after the version and count.
        var table = 0
        for _ in 0...track {
            table = try #require(data.range(of: Data("stco".utf8), in: table..<data.count)).upperBound
        }
        table += 4
        let count = Int(data.number(at: table))
        let group = pick(count)
        try #require(group < count)
        let entry = table + 4 + group * 4
        data.replaceSubrange(entry..<entry + 4, with: Data(bigEndian: UInt32(data.count + 1000)))
        try data.write(to: video)
    }

    /// Replaces the only edit of a video of 1 s, whose header is at its end, and has the time scale of its track.
    static func setEdits(of video: URL, _ ranges: [CMTimeRange]) throws {
        var data = try Data(contentsOf: video)
        let edits = try #require(data.range(of: Data("elst".utf8))).upperBound + 4
        try #require(data[edits - 4] == 0 && data.number(at: edits) == 1)
        let scale = Double(data.number(at: edits + 4)), start = Int(data.number(at: edits + 8))
        let entries = ranges.map { range in
            Data(bigEndian: UInt32(range.duration.seconds * scale))
                + Data(bigEndian: UInt32(start + Int(range.start.seconds * scale))) + Data(bigEndian: 0x10000)
        }
        try growHeader(["moov", "trak", "edts", "elst"], around: edits, by: (ranges.count - 1) * 12, in: &data)
        data.add(ranges.count - 1, at: edits)
        data.replaceSubrange(edits + 4..<edits + 16, with: Data(entries.joined()))
        try data.write(to: video)
    }

    /// Makes the file say that its track has no width and height.
    static func removeSize(of video: URL) throws {
        var data = try Data(contentsOf: video)
        let header = try #require(data.range(of: Data("tkhd".utf8))).lowerBound - 4
        // They are the last fields.
        let end = header + Int(data.number(at: header))
        data.replaceSubrange(end - 8..<end, with: Data(count: 8))
        try data.write(to: video)
    }

    /// Makes the last frame last for no time, although the video goes on. It must have had another length than the
    /// one before it.
    static func removeLastDuration(of video: URL) throws {
        var data = try Data(contentsOf: video)
        let table = try #require(data.range(of: Data("stts".utf8))).upperBound + 4
        let last = table + 4 + (Int(data.number(at: table)) - 1) * 8
        try #require(data.number(at: last) == 1)
        data.replaceSubrange(last + 4..<last + 8, with: Data(bigEndian: 0))
        try data.write(to: video)
    }

    /// Makes the last edit of the video show just one frame all the time, the one at `time` in the track.
    static func stopLastEdit(of video: URL, at time: CMTime = .zero) throws {
        var data = try Data(contentsOf: video)
        let edits = try #require(data.range(of: Data("elst".utf8))).upperBound
        try #require(data[edits] == 0)
        // Each has a duration, a start in the track, and a rate.
        let last = edits + 8 + (Int(data.number(at: edits + 4)) - 1) * 12
        data.replaceSubrange(last + 4..<last + 12, with: Data(bigEndian: UInt32(time.value)) + Data(count: 4))
        try data.write(to: video)
    }

    /// Makes room for `count` more bytes at `index` in the sizes of these parts of the header, which contain it.
    private static func growHeader(_ parts: [String], around index: Int, by count: Int, in data: inout Data) throws {
        for part in parts {
            let size = try #require(data.range(of: Data(part.utf8), options: .backwards, in: 0..<index)).lowerBound - 4
            // Otherwise the places of the frames would change.
            if part == "moov" { try #require(size + Int(data.number(at: size)) == data.count) }
            data.add(count, at: size)
        }
    }

    /// Makes the sound, the second track, say that decoding must start this many packets earlier, as other apps do
    /// for Opus. The header must be at the end of the file, as it gets longer.
    static func requireEarlierPackets(_ count: Int16, in video: URL) throws {
        var data = try Data(contentsOf: video)
        let first = try #require(data.range(of: Data("stts".utf8)))
        let table = try #require(data.range(of: Data("stts".utf8), in: first.upperBound..<data.count)).lowerBound - 4
        let sizes = try #require(data.range(of: Data("stsz".utf8), in: table..<data.count)).upperBound
        let packets = UInt32(data.number(at: sizes + 8))
        func part(_ name: String, _ numbers: [UInt32], _ rest: Data = Data()) -> Data {
            let content = numbers.reduce(Data(name.utf8)) { $0 + Data(bigEndian: $1) } + rest
            return Data(bigEndian: UInt32(content.count + 4)) + content
        }
        let roll = Data("roll".utf8).reduce(UInt32(0)) { $0 << 8 | UInt32($1) }
        let distance = UInt16(bitPattern: -count)
        // One kind of group, with entries of 2 bytes, and all packets in it.
        let groups = part("sgpd", [1 << 24, roll, 2, 1], Data([UInt8(distance >> 8), UInt8(distance & 0xFF)]))
            + part("sbgp", [0, roll, 1, packets, 1])
        try growHeader(["moov", "trak", "mdia", "minf", "stbl"], around: table, by: groups.count, in: &data)
        data.insert(contentsOf: groups, at: table)
        try data.write(to: video)
    }

    /// Makes the first or last packet of compressed sound last for this many samples. The header must be at the
    /// end of the file, as it gets longer.
    static func changePacket(isFirst: Bool, of video: URL, to length: UInt32) throws {
        var data = try Data(contentsOf: video)
        // How many packets have which length: a version, the number of entries, and the entries.
        let packet = Data(bigEndian: 1024)
        var table = data.startIndex
        repeat {
            table = try #require(data.range(of: Data("stts".utf8), in: table..<data.count)).upperBound
        } while data[table + 12..<table + 16] != packet || data.number(at: table + 4) != 1
        try growHeader(["moov", "trak", "mdia", "minf", "stbl", "stts"], around: table, by: 8, in: &data)
        data.add(1, at: table + 4)
        data.add(-1, at: table + 8)
        data.insert(contentsOf: Data(bigEndian: 1) + Data(bigEndian: length), at: table + (isFirst ? 8 : 16))
        try data.write(to: video)
    }

    /// Like a gradual change of speed: each of `count` steps is shown for `tenths` to
    /// `tenths` + 2 tenths of its length.
    static func slowDownInShortSteps(_ track: AVMutableMovieTrack, from start: Int64, count: Int64,
                                     perSecond: Int64 = 60, tenths: Int64 = 14) {
        let length = 24000 / perSecond
        // From the last to the first, which leaves the times of the others alone. Equal ones would be joined.
        for i in (0..<count).reversed() {
            let step = CMTimeRange(start: CMTime(value: start * 24000 + i * length, timescale: 24000),
                                   duration: CMTime(value: length, timescale: 24000))
            track.scaleTimeRange(step, toDuration: CMTime(value: length * (tenths + i % 3) / 10, timescale: 24000))
        }
    }

    /// Makes the file claim that the video lasts this many seconds. Not more than 2^53: AVFoundation
    /// writes a wrong duration then.
    static func claimDuration(_ seconds: Int64, of video: URL) async throws {
        let movie = AVMutableMovie(url: video)
        movie.timescale = 1
        let track = try #require(try await movie.loadTracks(withMediaType: .video).first)
        track.scaleTimeRange(try await track.load(.timeRange), toDuration: CMTime(value: seconds, timescale: 1))
        try movie.writeHeader(to: video, fileType: .mov, options: .addMovieHeaderToDestination)
    }

    /// Writes silence, as AAC if it's `compressed`.
    static func writeSilence(seconds: Int = 1, compressed: Bool = false, codec: AudioFormatID = kAudioFormatMPEG4AAC,
                             to url: URL) throws {
        let rate = codec == kAudioFormatOpus ? 48_000 : 44_100
        let length = AVAudioFrameCount(seconds * rate)
        guard let format = AVAudioFormat(standardFormatWithSampleRate: Double(rate), channels: 1),
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: length)
        else { throw TestSupportError.writerFailed(nil) }
        buffer.frameLength = length
        let settings: [String: Any] = [AVFormatIDKey: codec, AVSampleRateKey: rate, AVNumberOfChannelsKey: 1]
        try AVAudioFile(forWriting: url, settings: compressed ? settings : format.settings).write(from: buffer)
    }

    static func makeWithSound(seconds: Int, compressed: Bool, codec: AudioFormatID = kAudioFormatMPEG4AAC,
                              in folder: URL) async throws -> URL {
        let video = try await make(seconds: Double(seconds))
        defer { try? FileManager.default.removeItem(at: video) }
        let sound = folder.appendingPathComponent(compressed && codec == kAudioFormatMPEG4AAC ? "sound.m4a" : "sound.caf")
        try writeSilence(seconds: seconds, compressed: compressed, codec: codec, to: sound)
        let url = folder.appendingPathComponent("with-sound.mov")
        try await combine([(video, .video), (sound, .audio)], to: url) { _, _ in }
        return url
    }

    /// The video with a gap from 0.5 to 1.5 s, which has neither picture nor sound.
    static func makeWithGap(from video: URL, in folder: URL) async throws -> URL {
        let url = folder.appendingPathComponent("gap.mov")
        try await combine([(video, .video)], to: url) { _, track in
            track.insertEmptyTimeRange(CMTimeRange(start: CMTime(seconds: 0.5, preferredTimescale: 600),
                                                   end: CMTime(seconds: 1.5, preferredTimescale: 600)))
        }
        return url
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

    /// Makes an HEVC file no longer say what kinds of keyframes it has, like those from FFmpeg.
    static func hideKeyframeKinds(in video: URL) throws {
        var data = try Data(contentsOf: video)
        for box in ["sgpd", "sbgp"] {
            // The kind of sample group follows the version and flags.
            let type = try #require(data.range(of: Data(box.utf8))).upperBound + 4
            try #require(data[type..<type + 4] == Data("sync".utf8))
            data.replaceSubrange(type..<type + 4, with: Data("none".utf8))
        }
        try data.write(to: video)
    }

    /// Exports to a file in `folder`, MP4 by default, that starts with its header, so that it can still be
    /// opened after `keepFrames` has removed its last frames.
    static func exportWithHeaderFirst(_ asset: AVAsset, as fileType: AVFileType = .mp4,
                                      in folder: URL) async throws -> URL {
        let output = folder.appendingPathComponent(fileType == .mp4 ? "header-first.mp4" : "header-first.mov")
        let session = try #require(AVAssetExportSession(asset: asset, presetName: AVAssetExportPresetPassthrough))
        session.outputURL = output
        session.outputFileType = fileType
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

    /// Overwrites the frames of these times, in seconds, as if a download had left a gap in the file.
    static func damage(_ video: URL, _ times: Range<Double>, with byte: UInt8 = 0) async throws {
        let asset = AVURLAsset(url: video)
        let track = try #require(try await asset.loadTracks(withMediaType: .video).first)
        var data = try Data(contentsOf: video)
        // Tracks don't keep their asset.
        try withExtendedLifetime(asset) {
            let frame = try #require(track.makeSampleCursorAtFirstSampleInDecodeOrder())
            repeat {
                // Between the starts of frames, so that rounding doesn't matter.
                let time = frame.presentationTimeStamp.seconds + 0.01
                guard times.contains(time) else { continue }
                let location = frame.currentSampleStorageRange
                let bytes = Int(location.offset)..<Int(location.offset + location.length)
                data.replaceSubrange(bytes, with: Data(repeating: byte, count: bytes.count))
            } while frame.stepInDecodeOrder(byCount: 1) == 1
        }
        try data.write(to: video)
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

extension Data {
    init(bigEndian number: UInt32) {
        self = Swift.withUnsafeBytes(of: number.bigEndian) { Data($0) }
    }
}

private extension Data {
    /// Changes the big-endian number at this index.
    mutating func add(_ change: Int, at index: Int) {
        replaceSubrange(index..<index + 4, with: Data(bigEndian: UInt32(Int(number(at: index)) + change)))
    }

    /// The big-endian number at this index, as in the header of a movie.
    func number(at index: Int) -> UInt32 { self[index..<index + 4].reduce(0) { $0 << 8 | UInt32($1) } }
}

func isApproximately(_ a: Double, _ b: Double, tolerance: Double = 0.01) -> Bool {
    abs(a - b) <= tolerance
}

/// Expects a video to show the same frame at `time` as another one does at `originalTime`, in seconds.
func expectSameFrame(in video: URL, at time: Double, as original: URL, at originalTime: Double,
                     sourceLocation: SourceLocation = #_sourceLocation) async throws {
    let shown = try await TestVideo.grayLevel(of: video, at: CMTime(seconds: time, preferredTimescale: 600))
    let expected = try await TestVideo.grayLevel(of: original,
                                                 at: CMTime(seconds: originalTime, preferredTimescale: 600))
    #expect(abs(shown - expected) <= 1, "\(time) s, originally \(originalTime) s", sourceLocation: sourceLocation)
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

extension Exporter {
    /// `export` to a file in a folder that needs no following.
    @discardableResult
    static func export(asset: AVAsset, source: URL? = nil, timeRange: CMTimeRange?, to url: URL, suffix: String = "",
                       fileType: AVFileType,
                       makeWorkFolder: @escaping @Sendable (URL) throws -> URL = { try WorkFolders().make(for: $0) },
                       progress: @escaping @Sendable (Double) -> Void,
                       finish: (URL) async throws -> Void = { _ in }) async throws -> URL {
        try await export(asset: asset, source: source.map(FollowedItem.init), timeRange: timeRange,
                         to: FollowedItem(url.deletingLastPathComponent()), name: url.lastPathComponent, suffix: suffix,
                         fileType: fileType, makeWorkFolder: makeWorkFolder, progress: progress, finish: finish)
    }

    /// The same for `exportMerged`.
    @discardableResult
    static func exportMerged(asset: AVAsset, copy: AVURLAsset? = nil, source: URL? = nil, ranges: [CMTimeRange],
                             to url: URL, suffix: String = "", fileType: AVFileType,
                             placements: [CutPlacement] = CutPlacement.all,
                             makeWorkFolder: @escaping @Sendable (URL) throws -> URL = { try WorkFolders().make(for: $0) },
                             progress: @escaping @Sendable (Double) -> Void) async throws -> MergedExport {
        try await exportMerged(asset: asset, copy: copy, source: source.map(FollowedItem.init), ranges: ranges,
                               to: FollowedItem(url.deletingLastPathComponent()), name: url.lastPathComponent,
                               suffix: suffix, fileType: fileType, placements: placements,
                               makeWorkFolder: makeWorkFolder, progress: progress)
    }
}

extension EditorModel {
    /// `saveSnapshot` of the frame that the open video shows at `time`.
    @discardableResult
    func saveSnapshot(of asset: AVAsset, at time: CMTime, to output: URL) -> Task<Void, Never> {
        saveSnapshot(of: asset, snapshotFrame(at: time), to: output)
    }
}
