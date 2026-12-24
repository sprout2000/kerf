import AVFoundation
import Foundation
import Testing
@testable import Kerf

struct ExporterFileTypeTests {
    @Test(arguments: [
        ("clip.mov", AVFileType.mov, "mov"),
        ("clip.MP4", AVFileType.mp4, "mp4"),
        ("clip.m4v", AVFileType.m4v, "m4v"),
        ("clip.mkv", AVFileType.mov, "mov"),
    ])
    func sameAsSourceFollowsExtension(name: String, type: AVFileType, ext: String) {
        let result = Exporter.fileType(for: .source, source: URL(fileURLWithPath: "/tmp/\(name)"))
        #expect(result.0 == type)
        #expect(result.1 == ext)
    }

    @Test func explicitContainersIgnoreSourceExtension() {
        let source = URL(fileURLWithPath: "/tmp/clip.m4v")
        #expect(Exporter.fileType(for: .mov, source: source).0 == .mov)
        #expect(Exporter.fileType(for: .mp4, source: source).0 == .mp4)
    }

    @Test func unsupportedFileTypeErrorNamesTheFormat() {
        let message = ExportError.unsupportedFileType(.mp4).errorDescription ?? ""
        #expect(message.contains("MP4"))
    }
}

struct ExporterUniqueURLTests {
    @Test func returnsPlainNameWhenFree() throws {
        let folder = try TestVideo.makeTemporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }

        let url = Exporter.uniqueURL(in: folder, baseName: "clip", ext: "mov")
        #expect(url.lastPathComponent == "clip.mov")
    }

    @Test func appendsNumberWhenNameIsTaken() throws {
        let folder = try TestVideo.makeTemporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }

        FileManager.default.createFile(atPath: folder.appendingPathComponent("clip.mov").path, contents: Data())
        FileManager.default.createFile(atPath: folder.appendingPathComponent("clip 2.mov").path, contents: Data())

        let url = Exporter.uniqueURL(in: folder, baseName: "clip", ext: "mov")
        #expect(url.lastPathComponent == "clip 3.mov")
    }

    @Test func aBrokenSymbolicLinkTakesItsName() throws {
        let folder = try TestVideo.makeTemporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        try FileManager.default.createSymbolicLink(atPath: folder.appendingPathComponent("clip.mov").path,
                                                   withDestinationPath: "/nonexistent")

        let url = Exporter.uniqueURL(in: folder, baseName: "clip", ext: "mov")
        #expect(url.lastPathComponent == "clip 2.mov")
    }

    @Test(arguments: ["a", "が", "😀"])
    func longNamesAreShortenedToFit(character: String) throws {
        let folder = try TestVideo.makeTemporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let long = String(repeating: character, count: 250 / character.utf16.count)

        for ending in ["-stamp.mov", "-stamp 2.mov"] {
            let url = Exporter.uniqueURL(in: folder, baseName: long, suffix: "-stamp", ext: "mov")
            #expect(url.lastPathComponent.hasPrefix(character) && url.lastPathComponent.hasSuffix(ending))
            try Data().write(to: url)
        }
    }
}

/// End-to-end tests that write a real video and export it without re-encoding.
struct ExporterWorkFolderTests {
    /// Otherwise the finished file would be copied across volumes, without a way to cancel.
    @Test func theWorkFolderIsOnTheVolumeBehindASymbolicLink() throws {
        let folder = try TestVideo.makeTemporaryFolder()
        let volume = folder.appendingPathComponent("volume")
        func hdiutil(_ arguments: String...) throws {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/hdiutil")
            process.arguments = arguments
            process.standardOutput = FileHandle.nullDevice
            try process.run()
            process.waitUntilExit()
            try #require(process.terminationStatus == 0)
        }
        defer {
            try? hdiutil("detach", volume.path, "-force")
            try? FileManager.default.removeItem(at: folder)
        }
        let image = folder.appendingPathComponent("image.dmg")
        try hdiutil("create", "-size", "10m", "-fs", "HFS+", "-volname", "KerfTest", image.path)
        try hdiutil("attach", image.path, "-nobrowse", "-mountpoint", volume.path)
        let link = folder.appendingPathComponent("link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: volume)

        func device(_ url: URL) throws -> Int? {
            try FileManager.default.attributesOfItem(atPath: url.path)[.systemNumber] as? Int
        }
        let workFolder = try Exporter.makeWorkFolder(for: link.appendingPathComponent("a.mov"))
        defer { try? FileManager.default.removeItem(at: workFolder) }
        #expect(try device(workFolder) == device(volume))
        #expect(try device(workFolder) != device(folder))
    }
}

final class ExporterExportTests {
    let source: URL
    let folder: URL

    init() async throws {
        source = try await TestVideo.make(seconds: 2)
        folder = try TestVideo.makeTemporaryFolder()
    }

    deinit {
        try? FileManager.default.removeItem(at: source)
        try? FileManager.default.removeItem(at: folder)
    }

    @Test func exportsSingleRangeWithoutReencoding() async throws {
        let output = folder.appendingPathComponent("single.mov")
        try await Exporter.export(asset: AVURLAsset(url: source), timeRange: range(0.5, 1.5),
                                  to: output, fileType: .mov) { _ in }

        // Nothing else is left behind either.
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path) == ["single.mov"])
        #expect(isApproximately(try await TestVideo.duration(of: output), 1.0, tolerance: 0.1))
        #expect(try await TestVideo.videoCodec(of: output) == kCMVideoCodecType_H264)
    }

    @Test func exportsToMP4() async throws {
        let output = folder.appendingPathComponent("single.mp4")
        try await Exporter.export(asset: AVURLAsset(url: source), timeRange: range(0, 1),
                                  to: output, fileType: .mp4) { _ in }
        #expect(isApproximately(try await TestVideo.duration(of: output), 1.0, tolerance: 0.1))
    }

    @Test func reportsProgressUpToCompletion() async throws {
        let output = folder.appendingPathComponent("progress.mov")
        let recorder = ProgressRecorder()
        try await Exporter.export(asset: AVURLAsset(url: source), timeRange: nil,
                                  to: output, fileType: .mov) { recorder.record($0) }
        #expect(recorder.last == 1)
    }

    @Test func compositionPlaysRangesBackToBack() async throws {
        let asset = AVURLAsset(url: source)
        let composition = try await Exporter.makeComposition(asset: asset,
                                                             ranges: [range(0, 0.5), range(1, 1.5)])
        #expect(isApproximately(composition.duration.seconds, 1.0, tolerance: 0.05))
        #expect(composition.tracks(withMediaType: .video).count == 1)
    }

    @Test func mergedExportHasCombinedDuration() async throws {
        let asset = AVURLAsset(url: source)
        let composition = try await Exporter.makeComposition(asset: asset,
                                                             ranges: [range(0, 0.5), range(1, 1.5)])
        let output = folder.appendingPathComponent("merged.mov")
        try await Exporter.export(asset: composition, timeRange: nil, to: output, fileType: .mov) { _ in }
        #expect(isApproximately(try await TestVideo.duration(of: output), 1.0, tolerance: 0.1))
    }

    @Test func mergedExportKeepsEveryTrackAndTheMetadata() async throws {
        let rich = try await TestVideo.make(seconds: 2)
        defer { try? FileManager.default.removeItem(at: rich) }
        let date = "2020-01-02T03:04:05+0900"
        try await TestVideo.addExtras(to: rich, creationDate: date)

        let asset = AVURLAsset(url: rich)
        let output = folder.appendingPathComponent("rich.mov")
        try await Exporter.exportMerged(asset: asset, ranges: [range(0, 0.5), range(1, 1.5)],
                                        to: output, fileType: .mov) { _ in }

        let merged = AVURLAsset(url: output)
        let videos = try await merged.loadTracks(withMediaType: .video)
        try #require(videos.count == 2)
        #expect(try await videos[0].load(.isEnabled))
        #expect(try await !videos[1].load(.isEnabled))
        #expect(try await videos[1].load(.languageCode) == "jpn")

        let dates = AVMetadataItem.metadataItems(from: try await merged.load(.metadata),
                                                 filteredByIdentifier: .quickTimeMetadataCreationDate)
        #expect(try await dates.first?.load(.stringValue) == date)
    }

    @Test func mergedExportKeepsTheAudioVolume() async throws {
        let audio = folder.appendingPathComponent("audio.wav")
        try TestVideo.writeSilence(to: audio)
        let quiet = folder.appendingPathComponent("quiet.mov")
        try await TestVideo.combine([(source, .video), (audio, .audio)], to: quiet) { i, track in
            if i == 1 { track.preferredVolume = 0.25 }
        }

        let output = folder.appendingPathComponent("quiet-merged.mov")
        try await Exporter.exportMerged(asset: AVURLAsset(url: quiet), ranges: [range(0, 0.3), range(0.5, 0.8)],
                                        to: output, fileType: .mov) { _ in }
        for url in [quiet, output] {
            let track = try #require(try await AVURLAsset(url: url).loadTracks(withMediaType: .audio).first)
            #expect(try await track.load(.preferredVolume) == 0.25)
        }
    }

    @Test(arguments: [false, true])
    func proResInMP4IsReportedAsUnsupported(merged: Bool) async throws {
        let proRes = try await TestVideo.make(seconds: 1, codec: .proRes422)
        defer { try? FileManager.default.removeItem(at: proRes) }
        let asset = AVURLAsset(url: proRes)
        func export(_ name: String, _ type: AVFileType) async throws {
            let output = folder.appendingPathComponent(name)
            if merged {
                try await Exporter.exportMerged(asset: asset, ranges: [range(0, 0.3), range(0.5, 0.8)],
                                                to: output, fileType: type) { _ in }
            } else {
                try await Exporter.export(asset: asset, timeRange: range(0, 0.5), to: output, fileType: type) { _ in }
            }
        }
        do {
            try await export("prores.mp4", .mp4)
            Issue.record("ProRes was written to MP4")
        } catch ExportError.unsupportedFileType(let type) {
            #expect(type == .mp4)
        }
        try await export("prores.mov", .mov)
    }

    /// Timecode would be wrong after a gap, so it's only kept without one.
    @Test(arguments: [(1.0, true), (1.2, false)])
    func mergedExportKeepsTimecodeOnlyWithoutGaps(secondStart: Double, keepsTimecode: Bool) async throws {
        let rich = try await TestVideo.make(seconds: 2, withTimecode: true)
        defer { try? FileManager.default.removeItem(at: rich) }
        let output = folder.appendingPathComponent("timecode.mov")
        try await Exporter.exportMerged(asset: AVURLAsset(url: rich), ranges: [range(0.5, 1), range(secondStart, 1.5)],
                                        to: output, fileType: .mov) { _ in }

        let merged = AVURLAsset(url: output)
        let video = try #require(try await merged.loadTracks(withMediaType: .video).first)
        let timecodes = try await merged.loadTracks(withMediaType: .timecode)
        #expect(timecodes.count == (keepsTimecode ? 1 : 0))
        #expect(try await video.loadAssociatedTracks(ofType: .timecode).map(\.trackID) == timecodes.map(\.trackID))
    }

    @Test func aReadOnlyFolderFailsBeforeExporting() async throws {
        func setPermissions(_ mode: Int) throws {
            try FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: folder.path)
        }
        try setPermissions(0o500)
        defer { try? setPermissions(0o700) }

        let recorder = ProgressRecorder()
        do {
            try await Exporter.export(asset: AVURLAsset(url: source), timeRange: nil,
                                      to: folder.appendingPathComponent("holiday.mov"), fileType: .mov) {
                recorder.record($0)
            }
            Issue.record("The export succeeded")
        } catch let error as CocoaError {
            #expect(error.code == .fileWriteNoPermission)
            #expect(error.localizedDescription.contains("holiday.mov"))
        }
        // Progress is reported as soon as a session starts.
        #expect(recorder.last == nil)
    }

    /// The video starts with a silent track that ends before the merged ranges, so tracks are
    /// numbered differently in the export.
    @Test(arguments: [(AVFileType.mov, "mov"), (.mp4, "mp4")])
    func mergedExportKeepsTrackNamesAndLanguageChoices(type: AVFileType, ext: String) async throws {
        let silence = folder.appendingPathComponent("silence.caf")
        try TestVideo.writeSilence(to: silence)
        let movieURL = folder.appendingPathComponent("languages.mov")
        try await TestVideo.combine([(silence, .audio), (source, .video), (silence, .audio), (silence, .audio)],
                                    to: movieURL) { i, track in
            if i == 0 { track.removeTimeRange(range(0.1, 1)) }
            track.languageCode = i == 3 ? "jpn" : "eng"
            track.isEnabled = i != 3
        }
        func item(_ identifier: AVMetadataIdentifier, _ value: String) -> AVMetadataItem {
            let item = AVMutableMetadataItem()
            item.identifier = identifier
            item.dataType = kCMMetadataBaseDataType_UTF8 as String
            item.value = value as NSString
            return item
        }
        let movie = AVMutableMovie(url: movieURL)
        let audio = try await movie.loadTracks(withMediaType: .audio)
        try #require(audio.count == 3)
        for track in audio.dropFirst() { track.alternateGroupID = 1 }
        audio[0].metadata = [item(.quickTimeUserDataTrackName, "Intro")]
        audio[1].metadata = [item(.quickTimeUserDataTrackName, "Main")]
        audio[2].metadata = [item(.quickTimeUserDataTrackName, "Commentary"),
                             item(.quickTimeUserDataTaggedCharacteristic, "public.auxiliary-content")]
        try movie.writeHeader(to: movieURL, fileType: .mov, options: .addMovieHeaderToDestination)

        // Also from the format just written, whose names are stored differently.
        var input = movieURL
        for (name, outputType, outputExt) in [("first", type, ext), ("second", .mov, "mov")] {
            let output = folder.appendingPathComponent("\(name).\(outputExt)")
            let ranges = name == "first" ? [range(0.2, 0.6), range(0.7, 0.9)] : [range(0, 0.2), range(0.3, 0.5)]
            try await Exporter.exportMerged(asset: AVURLAsset(url: input), ranges: ranges,
                                            to: output, fileType: outputType) { _ in }
            let merged = AVURLAsset(url: output)
            let tracks = try await merged.loadTracks(withMediaType: .audio)
            #expect(tracks.count == 2)
            var names: [String?] = []
            for track in tracks { names.append(try await track.load(.metadata).first?.load(.stringValue)) }
            #expect(names == ["Main", "Commentary"])
            #expect(tracks.map { $0.hasMediaCharacteristic(.isAuxiliaryContent) } == [false, true])
            #expect(try await merged.loadMediaSelectionGroup(for: .audible)?.options.count == 2)
            #expect(try await merged.loadTracks(withMediaType: .video).count == 1)
            #expect(isApproximately(try await TestVideo.duration(of: output), name == "first" ? 0.6 : 0.4, tolerance: 0.1))
            // The frames can still be decoded.
            _ = try await TestVideo.grayLevel(of: output, at: CMTime(value: 3, timescale: 10))
            input = output
        }
    }

    /// Shared folders may let files be added but not deleted.
    @Test func anAddOnlyFolderOnlyGetsTheExport() async throws {
        func chmod(_ arguments: String...) throws {
            let process = try Process.run(URL(fileURLWithPath: "/bin/chmod"), arguments: arguments + [folder.path])
            process.waitUntilExit()
            try #require(process.terminationStatus == 0)
        }
        defer { try? chmod("-R", "-N") }
        try chmod("+a", "everyone deny delete_child")
        try chmod("+a", "everyone deny delete,file_inherit")

        try await Exporter.export(asset: AVURLAsset(url: source), timeRange: nil,
                                  to: folder.appendingPathComponent("a.mov"), fileType: .mov) { _ in }
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path) == ["a.mov"])
    }

    @Test func exportInAnAlreadyCancelledTaskThrowsCancellation() async throws {
        let output = folder.appendingPathComponent("cancelled.mov")
        let asset = AVURLAsset(url: source)
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            try await Exporter.export(asset: asset, timeRange: nil, to: output, fileType: .mov) { _ in }
        }
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(!FileManager.default.fileExists(atPath: output.path))
    }

    /// Another app may take the name while the export runs.
    @Test func aTakenDestinationIsKeptAndTheExportGetsAnotherName() async throws {
        let output = folder.appendingPathComponent("taken.mov")
        try Data("someone else's".utf8).write(to: output)
        let saved = try await Exporter.export(asset: AVURLAsset(url: source), timeRange: nil,
                                              to: output, fileType: .mov) { _ in }
        #expect(saved.lastPathComponent == "taken 2.mov")
        #expect(isApproximately(try await TestVideo.duration(of: saved), 2, tolerance: 0.1))
        #expect(try Data(contentsOf: output) == Data("someone else's".utf8))
    }

    /// Cancelling between creating and starting the session used to crash the app.
    @Test func cancellingAroundTheStartNeverCrashesOrLeavesAFile() async throws {
        let asset = AVURLAsset(url: source)
        for i in 0..<40 {
            let output = folder.appendingPathComponent("race-\(i).mov")
            let task = Task {
                try await Exporter.export(asset: asset, timeRange: nil, to: output, fileType: .mov) { _ in }
            }
            if i > 0 { try await Task.sleep(nanoseconds: UInt64(i) * 100_000) }
            task.cancel()
            do {
                try await task.value   // It may finish before the cancellation arrives.
            } catch {
                #expect(error is CancellationError)
                #expect(!FileManager.default.fileExists(atPath: output.path))
            }
        }
    }
}

/// Thread-safe sink for progress callbacks.
final class ProgressRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [Double] = []

    func record(_ value: Double) {
        lock.lock(); values.append(value); lock.unlock()
    }

    var last: Double? {
        lock.lock(); defer { lock.unlock() }
        return values.last
    }
}
