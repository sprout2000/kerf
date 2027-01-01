import AVFoundation
import Testing
@testable import Kerf

struct UnreadableSoundTests {
    private func box(_ type: String, _ content: Data...) -> Data {
        let content = Data(content.joined())
        return Data(bigEndian: UInt32(content.count + 8)) + Data(type.utf8) + content
    }

    private func track(_ id: UInt8, _ type: String, samples: UInt32 = 0, sizes: String = "stsz") -> Data {
        box("trak", box("tkhd", Data(count: 15) + [id] + Data(count: 68)),
            box("mdia", box("hdlr", Data(count: 8) + Data(type.utf8) + Data(count: 13)),
                box("minf", box("stbl", box(sizes, Data(count: 8) + Data(bigEndian: samples))))))
    }

    /// `empty` are tracks that it names, but has no samples of.
    private func fragment(_ ids: [UInt8], empty: [UInt8] = []) -> Data {
        let parts = (ids + empty).map { id in
            box("traf", box("tfhd", Data(count: 7) + [id]), box("trun", Data(count: 7) + [ids.contains(id) ? 1 : 0]))
        }
        return box("moof", Data(parts.joined())) + box("mdat", Data(count: 9))
    }

    /// Of a file with video and sound.
    private var fragmentedHeader: Data {
        box("ftyp", Data("isom".utf8)) + box("moov", track(1, "vide"), track(2, "soun"), box("mvex"))
    }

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
        let folder = try TestVideo.makeTemporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("fragmented.mp4")
        try (fragmentedHeader + fragment([1]) + fragment(hasSound ? [1, 2] : [1])).write(to: file)
        #expect(UnreadableSound.exists(in: file, besides: [1]) == hasSound)
        #expect(!UnreadableSound.exists(in: file, besides: [1, 2]))
        try (fragmentedHeader + fragment([1], empty: [2]) + fragment(hasSound ? [1, 2] : [1], empty: hasSound ? [] : [2]))
            .write(to: file)
        #expect(UnreadableSound.exists(in: file, besides: [1]) == hasSound)
    }

    /// Only so many are read, so it isn't clear whether any comes later. Better a warning too many.
    @Test func soundOfLongFragmentedFilesMayStartLate() throws {
        let folder = try TestVideo.makeTemporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("fragmented.mp4")
        let empty = Data(repeatElement(fragment([1], empty: [2]), count: 150).joined())
        try (fragmentedHeader + empty + fragment([1, 2])).write(to: file)
        #expect(UnreadableSound.exists(in: file, besides: [1]))
    }

    /// The sizes of the samples can also be in a compact box, or left out if there are none.
    @Test(arguments: ["stsz", "stz2", "none"])
    func soundThatIsOnlyDeclaredDoesNotCount(sizes: String) throws {
        let folder = try TestVideo.makeTemporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("fragmented.mp4")
        for (samples, sound, isUnreadable) in [(0, [], false), (0, [2], true), (1, [], sizes != "none")]
            as [(UInt32, [UInt8], Bool)] {
            let movie = box("moov", track(1, "vide", samples: 1), track(2, "soun", samples: samples, sizes: sizes), box("mvex"))
            try (box("ftyp", Data("isom".utf8)) + movie + fragment([1] + sound)).write(to: file)
            #expect(UnreadableSound.exists(in: file, besides: [1]) == isUnreadable, "\(samples), \(sound)")
        }
    }

    /// FFmpeg writes the first fragment that way by default. Short files have no other.
    @Test func soundAtTheStartOfFragmentedFilesCounts() throws {
        let folder = try TestVideo.makeTemporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("fragmented.mp4")
        let tracks = [track(1, "vide", samples: 1), track(2, "soun", samples: 1)]
        let movie = box("moov", Data(tracks.joined()), box("mvex"))
        for rest in [Data(), fragment([1])] {
            try (box("ftyp", Data("isom".utf8)) + movie + box("mdat", Data(count: 9)) + rest).write(to: file)
            #expect(UnreadableSound.exists(in: file, besides: [1]))
            #expect(!UnreadableSound.exists(in: file, besides: [1, 2]))
        }
    }

    /// Bytes for the packets of a stream, with checksums that nothing checks.
    private func table(_ type: UInt8, _ content: [UInt8]) -> [UInt8] {
        let length = 5 + content.count + 4
        return [type, 0xB0 | UInt8(length >> 8), UInt8(length & 0xFF), 0, 1, 0xC1, 0, 0] + content + [0, 0, 0, 0]
    }

    private func programTable(_ streams: [(type: UInt8, id: UInt8, descriptors: [UInt8])]) -> [UInt8] {
        table(2, [0xE0, 0, 0xF0, 0] + streams.flatMap {
            [$0.type, 0xE1, $0.id, 0xF0, UInt8($0.descriptors.count)] + $0.descriptors
        })
    }

    private func packet(_ id: Int, isStart: Bool = true, _ content: [UInt8]) -> Data {
        Data([0x47, (isStart ? 0x40 : 0) | UInt8(id >> 8), UInt8(id & 0xFF), 0x10] + content
             + [UInt8](repeating: 0xFF, count: 184 - content.count))
    }

    /// With programs whose tables are all in packets with the ID 0x20. `tables` are the contents of these.
    private func stream(programs: Int = 1, tables: [Data], sound: [Int]) -> Data {
        let list = table(0, (1...programs).flatMap { [0, UInt8($0), 0xE0, 0x20] })
        let start = packet(0, [0] + list) + Data(tables.joined())
        // Private data, as AC-3, AC-4, and DTS are.
        return start + Data(sound.map { packet($0, [0, 0, 1, 0xBD]) }.joined()) + Data((0..<5).map { _ in packet(0x1FFF, []) }.joined())
    }

    private func hasUnreadableSound(_ stream: Data, besides tracks: Set<CMPersistentTrackID>) throws -> Bool {
        let folder = try TestVideo.makeTemporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("stream.ts")
        try stream.write(to: file)
        return UnreadableSound.exists(in: file, besides: tracks)
    }

    /// The system only lists one program. The table of another one mustn't hide it.
    @Test func programsWithTablesInTheSamePacketsAreToldApart() throws {
        let first = programTable([(0x1B, 1, []), (0x82, 2, [])])
        let second = programTable([(0x1B, 3, []), (0x0F, 4, [])])
        let split = first.count / 2
        // Fills up a packet, so that the first table ends in the next.
        let filler = table(0x42, [UInt8](repeating: 0, count: 183 - split - 12))
        let tables: [String: [Data]] = [
            "in packets of their own": [packet(0x20, [0] + first), packet(0x20, [0] + second)],
            "one after another in a packet": [packet(0x20, [0] + first + second)],
            "across packets": [packet(0x20, [0] + filler + first.prefix(split)),
                               packet(0x20, [UInt8(first.count - split)] + first.dropFirst(split) + second)],
        ]
        for (name, tables) in tables {
            let stream = stream(programs: 2, tables: tables, sound: [0x102, 0x104])
            #expect(try hasUnreadableSound(stream, besides: [0x101]), "\(name)")
            #expect(try hasUnreadableSound(stream, besides: [0x103]), "\(name)")
            #expect(try !hasUnreadableSound(stream, besides: [0x101, 0x102]), "\(name)")
            #expect(try !hasUnreadableSound(stream, besides: [0x103, 0x104]), "\(name)")
        }
    }

    /// These tell what is in private data.
    @Test(arguments: [
        ([0x7F, 2, 0x15, 0], true),  // AC-4 in European broadcasts
        ([0x7F, 2, 0x0E, 0], true),  // DTS-HD
        ([0x7F, 2, 0x04, 0], false),  // Another extension
        ([0x7F, 0], false),
        ([0x0A, 4, 0x64, 0x65, 0x75, 0, 0x7F, 1, 0x15], true),  // After a language
        ([0x6A, 1, 0], true),  // AC-3
        ([0x05, 4, 0x4F, 0x70, 0x75, 0x73], true),  // Opus
        ([0x59, 1, 0], false),  // Subtitles
        ([], false),
    ] as [([UInt8], Bool)])
    func soundInPrivateDataIsRecognized(descriptors: [UInt8], isSound: Bool) throws {
        let table = programTable([(0x1B, 1, []), (0x06, 2, descriptors)])
        let stream = stream(tables: [packet(0x20, [0] + table)], sound: [0x102])
        #expect(try hasUnreadableSound(stream, besides: [0x101]) == isSound)
    }

    /// FFmpeg lists MPEG sound in M2TS files like this. Only the stream IDs of its packets tell.
    @Test(arguments: [(UInt8(0xC0), true), (0xDF, true), (0xBD, false), (0xE0, false)])
    func mpegSoundListedAsPrivateDataIsRecognized(streamID: UInt8, isSound: Bool) throws {
        let table = programTable([(0x1B, 1, []), (0x06, 2, [])])
        let stream = stream(tables: [packet(0x20, [0] + table)], sound: []) + packet(0x102, [0, 0, 1, streamID])
        #expect(try hasUnreadableSound(stream, besides: [0x101]) == isSound)
        #expect(try !hasUnreadableSound(stream, besides: [0x101, 0x102]))
    }

    /// As from a recording that starts with something else, or that lost a part.
    @Test func soundIsFoundIfThePacketsAreMoved() throws {
        let table = programTable([(0x1B, 1, []), (0x82, 2, [])])
        let stream = stream(tables: [packet(0x20, [0] + table)], sound: [0x102])
        #expect(try hasUnreadableSound(Data(count: 700) + stream, besides: [0x101]))
        // Such as the answer of a server.
        #expect(try hasUnreadableSound(Data(repeating: 0x41, count: 1200) + stream, besides: [0x101]))
        // The first packets are fine, so that the stream is recognized.
        let start = Data((0..<5).map { _ in packet(0x1FFF, []) }.joined())
        for lost in [50, 187] {
            #expect(try hasUnreadableSound(start + stream.prefix(188) + packet(0x1FFF, []).dropLast(lost) + stream.dropFirst(188),
                                           besides: [0x101]), "\(lost)")
        }
    }

    /// Commentaries on Blu-ray discs.
    @Test(arguments: [UInt8(0xA1), 0xA2])
    func secondarySoundIsRecognized(type: UInt8) throws {
        let table = programTable([(0x1B, 1, []), (0x81, 2, []), (type, 3, [])])
        let stream = stream(tables: [packet(0x20, [0] + table)], sound: [0x102, 0x103])
        #expect(try hasUnreadableSound(stream, besides: [0x101, 0x102]))
        #expect(try !hasUnreadableSound(stream, besides: [0x101, 0x102, 0x103]))
    }

    /// The system only leaves out DTS, which has the numbers from 0x88. The IDs are those it gives the tracks.
    @Test func soundThatTheSystemLeavesOutIsFoundInProgramStreams() throws {
        func part(_ type: UInt8, _ content: [UInt8]) -> Data {
            Data([0, 0, 1, type, UInt8(content.count >> 8), UInt8(content.count & 0xFF)] + content)
        }
        func sound(_ number: UInt8) -> Data { part(0xBD, [0x80, 0x80, 2, 0xFF, 0xFF, number] + [UInt8](repeating: 1, count: 300)) }
        // With two more bytes at the end.
        let pack = Data([0, 0, 1, 0xBA, 0x44, 0, 4, 0, 4, 1, 0, 0, 3, 0xFA, 0xFF, 0xFF])
        let video = part(0xE0, [UInt8](repeating: 1, count: 500))
        #expect(try hasUnreadableSound(pack + video + sound(0x88), besides: [0xE0]))
        #expect(try hasUnreadableSound(pack + video + sound(0x80) + pack + sound(0x88), besides: [0xE0, 0xBD80]))
        #expect(try !hasUnreadableSound(pack + video + sound(0x80), besides: [0xE0, 0xBD80]))
        #expect(try !hasUnreadableSound(pack + video + part(0xC0, [1, 2, 3]), besides: [0xE0, 0xC0]))
        // Subtitles.
        #expect(try !hasUnreadableSound(pack + video + sound(0x20), besides: [0xE0]))
        // Any prefix, as after a download that stopped.
        let whole = pack + video + sound(0x88)
        for length in 0..<whole.count where length % 7 == 0 || length < 40 {
            _ = try hasUnreadableSound(whole.prefix(length), besides: [0xE0])
        }
    }

    /// Checked whenever a video is opened, which may be long and on a slow network drive.
    @Test func littleIsReadOfMovies() throws {
        let folder = try TestVideo.makeTemporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("large.mp4")
        // 1 GB of media data comes first. It takes no space on the disk.
        let size = 1 << 30
        let start = box("ftyp", Data("isom".utf8)) + Data(bigEndian: UInt32(size)) + Data("mdat".utf8)
        try start.write(to: url)
        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }
        try handle.seek(toOffset: UInt64(start.count - 8 + size))
        try handle.write(contentsOf: box("moov", track(1, "vide", samples: 1), track(2, "soun", samples: 1)))

        let file = try CountingFile(url)
        // So it was read up to the end.
        #expect(UnreadableSound.exists(in: file, besides: [1]))
        #expect(file.bytesRead < 4096 && file.reads < 100, "\(file.bytesRead) bytes in \(file.reads) reads")
    }

    /// Long recordings have thousands of fragments all over the file.
    @Test(arguments: [
        // All sound is listed, so the fragments don't matter.
        (tracks: [1, 2], hasSound: true, isUnreadable: false, most: 0),
        // The first one tells.
        (tracks: [1], hasSound: true, isUnreadable: true, most: 1),
        // There's none.
        (tracks: [1], hasSound: false, isUnreadable: false, most: 100),
    ] as [(tracks: Set<CMPersistentTrackID>, hasSound: Bool, isUnreadable: Bool, most: Int)])
    func fewFragmentsAreRead(tracks: Set<CMPersistentTrackID>, hasSound: Bool, isUnreadable: Bool, most: Int) throws {
        let folder = try TestVideo.makeTemporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("fragmented.mp4")
        let part = fragment(hasSound ? [1, 2] : [1])
        try (fragmentedHeader + Data(repeatElement(part, count: 2000).joined())).write(to: url)

        let file = try CountingFile(url)
        #expect(UnreadableSound.exists(in: file, besides: tracks) == isUnreadable)
        let end = fragmentedHeader.count + most * part.count
        // The beginning is always read, to tell the format.
        #expect(file.furthestRead <= max(1024, end + 16), "\(file.furthestRead) of \(end)")
        #expect(file.reads < 100 + most * 10, "\(file.reads) reads")
    }

    @Test func onlyTheBeginningOfStreamsIsRead() async throws {
        let folder = try TestVideo.makeTemporaryFolder()
        let video = try await TestVideo.make(seconds: 2)
        defer { [folder, video].forEach { try? FileManager.default.removeItem(at: $0) } }
        let url = try await TestVideo.makeTransportStream(from: video, soundType: 0x82, in: folder)
        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }
        try handle.truncate(atOffset: 20 << 20)

        let file = try CountingFile(url)
        #expect(UnreadableSound.exists(in: file, besides: [0x110]))
        #expect(file.furthestRead <= 8 << 20 && file.reads <= 2, "\(file.furthestRead) bytes in \(file.reads) reads")
    }
}

/// Counts what is read of a file.
private final class CountingFile: SeekableFile {
    private let file: FileHandle
    private(set) var reads = 0
    private(set) var bytesRead = 0
    private(set) var furthestRead = 0

    init(_ url: URL) throws { file = try FileHandle(forReadingFrom: url) }

    func seek(toOffset offset: UInt64) throws { try file.seek(toOffset: offset) }

    func seekToEnd() throws -> UInt64 { try file.seekToEnd() }

    func read(upToCount count: Int) throws -> Data? {
        let data = try file.read(upToCount: count)
        reads += 1
        bytesRead += data?.count ?? 0
        furthestRead = max(furthestRead, Int(try file.offset()))
        return data
    }
}
