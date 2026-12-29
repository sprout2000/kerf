import AVFoundation
import Testing
@testable import Kerf

struct UnreadableSoundTests {
    private func hasUnreadableSound(_ file: URL) async throws -> Bool {
        let tracks = try await AVURLAsset(url: file).load(.tracks)
        return UnreadableSound.exists(in: file, besides: Set(tracks.map(\.trackID)))
    }

    @Test func soundThatTheSystemLeavesOutIsFoundInMovies() async throws {
        let folder = try TestVideo.makeTemporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let video = try await TestVideo.makeWithUnreadableSound(in: folder)
        try #require(try await AVURLAsset(url: video).loadTracks(withMediaType: .audio).isEmpty)
        #expect(try await hasUnreadableSound(video))
        #expect(try await !hasUnreadableSound(folder.appendingPathComponent("with-sound.mov")))
    }

    @Test(arguments: [(UInt8(0x0F), false), (0x82, true)])
    func soundThatTheSystemLeavesOutIsFoundInStreams(type: UInt8, isUnreadable: Bool) async throws {
        let folder = try TestVideo.makeTemporaryFolder()
        let video = try await TestVideo.make(seconds: 2)
        defer { [folder, video].forEach { try? FileManager.default.removeItem(at: $0) } }
        let stream = try await TestVideo.makeTransportStream(from: video, soundType: type, in: folder)
        try #require(try await AVURLAsset(url: stream).loadTracks(withMediaType: .audio).isEmpty == isUnreadable)
        #expect(try await hasUnreadableSound(stream) == isUnreadable)

        // As from camcorders, with four more bytes before each packet.
        let data = try Data(contentsOf: stream)
        let packets = stride(from: 0, to: data.count, by: 188).map { Data(count: 4) + data[$0..<$0 + 188] }
        let recording = folder.appendingPathComponent("recording.m2ts")
        try Data(packets.joined()).write(to: recording)
        #expect(UnreadableSound.exists(in: recording, besides: isUnreadable ? [0x110] : [0x110, 0x101]) == isUnreadable)
    }

    @Test func nothingIsReportedIfItIsNotClear() async throws {
        let folder = try TestVideo.makeTemporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let video = try await TestVideo.makeWithUnreadableSound(in: folder)
        // The tracks may be numbered in another way than expected.
        #expect(!UnreadableSound.exists(in: video, besides: [99]))
        #expect(!UnreadableSound.exists(in: video, besides: []))
        #expect(!UnreadableSound.exists(in: folder.appendingPathComponent("none.mp4"), besides: [1]))
        #expect(try await !hasUnreadableSound(TestVideo.makeAVI(frames: 30, in: folder)))
        // Any prefix, as after a download that stopped.
        let data = try Data(contentsOf: video)
        let part = folder.appendingPathComponent("part.mp4")
        for length in stride(from: 0, to: data.count, by: max(1, data.count / 200)) {
            try data.prefix(length).write(to: part)
            _ = UnreadableSound.exists(in: part, besides: [1])
        }
    }

    /// Recorders may declare sound in fragmented files, but never write any.
    @Test(arguments: [false, true])
    func soundOfFragmentedFilesOnlyCountsIfThereIsAny(hasSound: Bool) throws {
        func box(_ type: String, _ content: Data...) -> Data {
            let content = Data(content.joined())
            return Data([0, 0, UInt8((content.count + 8) >> 8), UInt8((content.count + 8) & 0xFF)]) + Data(type.utf8) + content
        }
        func track(_ id: UInt8, _ type: String) -> Data {
            box("trak", box("tkhd", Data(count: 15) + [id] + Data(count: 68)),
                box("mdia", box("hdlr", Data(count: 8) + Data(type.utf8) + Data(count: 13)),
                    box("minf", box("stbl", box("stsz", Data(count: 12))))))
        }
        func fragment(_ ids: [UInt8]) -> Data {
            box("moof", Data(ids.map { box("traf", box("tfhd", Data(count: 7) + [$0])) }.joined())) + box("mdat", Data(count: 9))
        }
        let folder = try TestVideo.makeTemporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("fragmented.mp4")
        let header = box("ftyp", Data("isom".utf8)) + box("moov", track(1, "vide"), track(2, "soun"), box("mvex"))
        try (header + fragment([1]) + fragment(hasSound ? [1, 2] : [1])).write(to: file)
        #expect(UnreadableSound.exists(in: file, besides: [1]) == hasSound)
        #expect(!UnreadableSound.exists(in: file, besides: [1, 2]))
    }
}
