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
            let summary = await MediaSummary.describe(try await AVURLAsset(url: video).load(.tracks))
            #expect(summary.components(separatedBy: " · ").map { $0.components(separatedBy: " ").suffix(2).first } == fps)
        }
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
            let summary = await MediaSummary.describe(try await asset.load(.tracks))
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
        let summary = await MediaSummary.describe(try await AVURLAsset(url: joined).load(.tracks))
        #expect(summary.hasPrefix("H.264/jpeg 64×64"), "\(summary)")
    }

    /// Some old codecs have codes with control characters.
    @Test func unknownCodecsHaveReadableNames() {
        #expect(MediaSummary.codecName(kAudioFormatDVIIntelIMA) == "?")
        #expect(MediaSummary.codecName(kAudioFormatMPEGLayer3) == ".mp3")
        #expect(MediaSummary.codecName(kAudioFormatQUALCOMM) == "Qclp")
    }
}
