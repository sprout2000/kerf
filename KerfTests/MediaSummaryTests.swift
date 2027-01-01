import AVFoundation
import Testing
@testable import Kerf

struct MediaSummaryTests {
    /// Pixels that aren't square make the width fractional.
    @Test func sizesAreRounded() {
        #expect(MediaSummary.picture(codec: "H.264", size: CGSize(width: 872.727, height: 480), fps: nil)
                == "H.264 873×480")
        #expect(MediaSummary.picture(codec: "H.264", size: CGSize(width: -1080, height: 1920), fps: 25)
                == "H.264 1080×1920 25 fps")
    }

    /// Such as one frame an hour.
    @Test func aFrameRateThatRoundsToZeroIsLeftOut() {
        #expect(MediaSummary.picture(codec: "H.264", size: CGSize(width: 640, height: 480), fps: 1.0 / 3600)
                == "H.264 640×480")
        #expect(MediaSummary.picture(codec: "H.264", size: CGSize(width: 640, height: 480), fps: 0.001)
                == "H.264 640×480 \(0.001.formatted()) fps")
    }

    /// Such as those with pictures of chapters.
    @Test func disabledVideoTracksAreLeftOut() async throws {
        let folder = try TestVideo.makeTemporaryFolder()
        let hidden = try await TestVideo.make(seconds: 1, frameDuration: CMTime(value: 1, timescale: 10))
        let shown = try await TestVideo.make(seconds: 1)
        defer { [folder, hidden, shown].forEach { try? FileManager.default.removeItem(at: $0) } }
        for (enabled, fps) in [([false, true], ["30"]), ([true, true], ["10", "30"]), ([false, false], ["10"])] {
            let video = folder.appendingPathComponent("\(UUID()).mov")
            try await TestVideo.combine([(hidden, .video), (shown, .video)], to: video) { i, track in
                track.isEnabled = enabled[i]
            }
            let summary = await MediaSummary.describe(AVURLAsset(url: video))
            #expect(summary.components(separatedBy: " · ").map { $0.components(separatedBy: " ").suffix(2).first } == fps)
        }
    }

    /// The system shows them like other pictures if their track is turned on.
    @Test func picturesOfChaptersAreLeftOut() async throws {
        let folder = try TestVideo.makeTemporaryFolder()
        let pictures = try await TestVideo.make(seconds: 1, frameDuration: CMTime(value: 1, timescale: 10))
        let video = try await TestVideo.make(seconds: 1)
        defer { [folder, pictures, video].forEach { try? FileManager.default.removeItem(at: $0) } }
        let both = folder.appendingPathComponent("both.mov")
        try await TestVideo.combine([(video, .video), (pictures, .video)], to: both) { _, _ in }
        try await TestVideo.makeChapterPictures(in: both)
        let loaded = try await AVURLAsset(url: both).loadTracks(withMediaType: .video)
        for track in loaded { try #require(try await track.load(.isEnabled)) }
        let summary = await MediaSummary.describe(AVURLAsset(url: both))
        #expect(summary == "H.264 64×64 30 fps", "\(summary)")
    }

    /// The app uses the first track that is turned on, whatever it is.
    @Test(arguments: [(false, "H.264 64×64 10 fps"), (true, "H.264 64×64 10 fps · H.264 64×64 30 fps")])
    func picturesOfChaptersAreListedIfTheyComeFirst(isVideoEnabled: Bool, expected: String) async throws {
        let folder = try TestVideo.makeTemporaryFolder()
        let pictures = try await TestVideo.make(seconds: 1, frameDuration: CMTime(value: 1, timescale: 10))
        let video = try await TestVideo.make(seconds: 1)
        defer { [folder, pictures, video].forEach { try? FileManager.default.removeItem(at: $0) } }
        let both = folder.appendingPathComponent("both.mov")
        try await TestVideo.combine([(pictures, .video), (video, .video)], to: both) { i, track in
            track.isEnabled = i == 0 || isVideoEnabled
        }
        let movie = AVMutableMovie(url: both)
        let tracks = try await movie.loadTracks(withMediaType: .video)
        tracks[1].addTrackAssociation(to: tracks[0], type: .chapterList)
        try movie.writeHeader(to: both, fileType: .mov, options: .addMovieHeaderToDestination)
        let asset = AVURLAsset(url: both)
        try #require(try await !Exporter.chapterTrackIDs(of: asset).isEmpty)
        let summary = await MediaSummary.describe(asset)
        #expect(summary == expected, "\(summary)")
    }

    /// As in podcasts. The app shows them then.
    @Test func picturesOfChaptersAreListedWithoutAnotherVideo() async throws {
        let folder = try TestVideo.makeTemporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let movie = try await TestVideo.makeWithSound(seconds: 1, compressed: true, in: folder)
        let podcast = folder.appendingPathComponent("podcast.mov")
        try await TestVideo.combine([(movie, .audio), (movie, .video)], to: podcast) { _, _ in }
        try await TestVideo.makeChapterPictures(of: .audio, in: podcast)
        let asset = AVURLAsset(url: podcast)
        try #require(try await !Exporter.chapterTrackIDs(of: asset).isEmpty)
        let summary = await MediaSummary.describe(asset)
        #expect(summary.contains("H.264 64×64 30 fps"), "\(summary)")
    }

    @Test func aMissingSizeIsTakenFromThePictures() async throws {
        let folder = try TestVideo.makeTemporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = try TestVideo.makeWithOpenKeyframes(in: folder)
        let expected = await MediaSummary.describe(AVURLAsset(url: url))
        try TestVideo.removeSize(of: url)
        let asset = AVURLAsset(url: url)
        try #require(try await asset.loadTracks(withMediaType: .video).first?.load(.naturalSize) == .zero)
        #expect(await MediaSummary.describe(asset) == expected)
    }

    @Test func commonCodecsHaveTheirNames() async throws {
        let folder = try TestVideo.makeTemporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let summary = await MediaSummary.describe(AVURLAsset(url: try TestVideo.makeAV1(in: folder)))
        #expect(summary.hasPrefix("AV1 "), "\(summary)")
        #expect(MediaSummary.codecName(kCMVideoCodecType_MPEG2Video) == "MPEG-2")
        #expect(MediaSummary.codecName(kAudioFormatMPEG4AAC_ELD) == "AAC")
    }

    /// The system tells the size without the shape of the pixels for transport streams only.
    @Test func sizesAreThoseOnScreenInAllFormats() async throws {
        let folder = try TestVideo.makeTemporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let stream = try TestVideo.makeTransportStreamWithWidePixels(in: folder)
        let movie = folder.appendingPathComponent("wide.mov")
        try await Exporter.export(asset: AVURLAsset(url: stream), timeRange: nil, to: movie, fileType: .mov) { _ in }
        for file in [stream, movie] {
            let asset = AVURLAsset(url: file)
            let summary = await MediaSummary.describe(asset)
            #expect(summary.hasPrefix("H.264 85×64 "), "\(file.pathExtension): \(summary)")
        }
    }

    /// As after joining clips without encoding them again.
    @Test func allCodecsOfATrackAreNamed() async throws {
        let folder = try TestVideo.makeTemporaryFolder()
        let clips = [try await TestVideo.make(seconds: 1), try await TestVideo.make(seconds: 1, codec: .jpeg),
                     try await TestVideo.make(seconds: 1)]
        defer { ([folder] + clips).forEach { try? FileManager.default.removeItem(at: $0) } }
        let composition = AVMutableComposition()
        let target = try #require(composition.addMutableTrack(withMediaType: .video,
                                                              preferredTrackID: kCMPersistentTrackID_Invalid))
        let assets = clips.map { AVURLAsset(url: $0) }
        for asset in assets {
            let track = try #require(try await asset.loadTracks(withMediaType: .video).first)
            try target.insertTimeRange(try await track.load(.timeRange), of: track, at: composition.duration)
        }
        let joined = folder.appendingPathComponent("joined.mov")
        try await Exporter.export(asset: composition, timeRange: nil, to: joined, fileType: .mov) { _ in }
        withExtendedLifetime(assets) {}
        let summary = await MediaSummary.describe(AVURLAsset(url: joined))
        #expect(summary.hasPrefix("H.264/jpeg 64×64"), "\(summary)")
    }

    /// Some old codecs have codes with control characters.
    @Test func unknownCodecsHaveReadableNames() {
        #expect(MediaSummary.codecName(kAudioFormatDVIIntelIMA) == "?")
        #expect(MediaSummary.codecName(kAudioFormatMPEGLayer3) == "MP3")
        #expect(MediaSummary.codecName(0x2E6F_6C64) == ".old")
        #expect(MediaSummary.codecName(kAudioFormatQUALCOMM) == "Qclp")
    }
}
