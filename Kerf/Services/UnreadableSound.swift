import AVFoundation

/// Finds sound that macOS can't read, such as MP3 in MP4 files or DTS. The system doesn't list its tracks, so they would
/// be missing from exports without a word.
enum UnreadableSound {
    /// Whether the file has sound that isn't among the tracks that the system lists. False if that isn't clear.
    static func exists(in file: URL, besides tracks: Set<CMPersistentTrackID>,
                       isCancelled: () -> Bool = { false }) -> Bool {
        guard let handle = try? FileHandle(forReadingFrom: file) else { return false }
        defer { try? handle.close() }
        return exists(in: handle, besides: tracks, isCancelled: isCancelled)
    }

    static func exists(in file: some SeekableFile, besides tracks: Set<CMPersistentTrackID>,
                       isCancelled: () -> Bool = { false }) -> Bool {
        guard let beginning = try? read(1024, at: 0, of: file) else { return false }
        let programs = (try? programStream(in: file, startingWith: beginning).map { [$0] }
            ?? streamPrograms(in: file, startingWith: beginning)
            ?? [movieTracks(in: file, besides: tracks, isCancelled: isCancelled)]) ?? []
        // The system only lists the tracks of one program of a stream. Its track IDs are those in the file.
        return programs.contains { program in
            !tracks.isEmpty && tracks.isSubset(of: program.all) && !program.sound.isSubset(of: tracks)
        }
    }

    private struct Program: Hashable {
        var all: Set<CMPersistentTrackID> = []
        var sound: Set<CMPersistentTrackID> = []
        /// What the table of a stream doesn't tell the kind of.
        var unknown: Set<CMPersistentTrackID> = []
    }

    // MARK: - Movies

    /// Only reads what is needed, as the tables of long videos are large.
    private static func read(_ count: Int, at offset: UInt64, of file: some SeekableFile) throws -> [UInt8] {
        try file.seek(toOffset: offset)
        return [UInt8](try file.read(upToCount: count) ?? Data())
    }

    /// Of the sound that isn't among `tracks`, only that which has data.
    private static func movieTracks(in file: some SeekableFile, besides tracks: Set<CMPersistentTrackID>,
                                    isCancelled: () -> Bool) throws -> Program {
        /// Up to the first box that is damaged, or for which `body` returns false.
        func forEachBox(in range: Range<UInt64>, _ body: (MovieBox) throws -> Bool) throws {
            var offset = range.lowerBound
            while !isCancelled(), offset < range.upperBound,
                  let box = try MovieBox(at: offset, before: range.upperBound, of: file), try body(box) {
                offset += box.size
            }
        }
        /// Goes no further than needed: fragmented files can have thousands of boxes.
        func content(_ path: String..., in box: Range<UInt64>) throws -> Range<UInt64>? {
            var range = box
            for type in path {
                var found: MovieBox?
                try forEachBox(in: range) { box in
                    if box.type == type { found = box }
                    return found == nil
                }
                guard let found else { return nil }
                range = found.content
            }
            return range
        }
        var program = Program()
        let whole = try 0..<file.seekToEnd()
        guard let movie = try content("moov", in: whole) else { return program }
        var parts: [MovieBox] = []
        try forEachBox(in: movie) { box in
            parts.append(box)
            return true
        }
        var withoutData: Set<CMPersistentTrackID> = []
        let isFragmented = parts.contains { $0.type == "mvex" }
        for track in parts where track.type == "trak" {
            guard let header = try content("tkhd", in: track.content),
                  let handler = try content("mdia", "hdlr", in: track.content) else { continue }
            // Version 1 has longer dates before the ID.
            let start = try read(24, at: header.lowerBound, of: file)
            guard start.count == 24 else { continue }
            let id = CMPersistentTrackID(truncatingIfNeeded: MovieBox.number(start[0] == 1 ? start[20..<24] : start[12..<16]))
            program.all.insert(id)
            guard try read(12, at: handler.lowerBound, of: file).suffix(4) == Array("soun".utf8)[...] else { continue }
            // Nothing is lost with an empty track. In fragmented files, the data may only come later.
            let sizes = try content("mdia", "minf", "stbl", "stsz", in: track.content)
                ?? content("mdia", "minf", "stbl", "stz2", in: track.content)
            let count = try sizes.map { try MovieBox.number(read(12, at: $0.lowerBound, of: file).suffix(4)) }
            if count == 0 || count == nil && isFragmented {
                if isFragmented, !tracks.contains(id) { withoutData.insert(id) }
                continue
            }
            program.sound.insert(id)
        }
        guard !withoutData.isEmpty else { return program }

        func hasSamples(_ part: MovieBox) throws -> Bool {
            var found = false
            try forEachBox(in: part.content) { run in
                // After the version and flags.
                if run.type == "trun" {
                    found = try MovieBox.number(read(8, at: run.content.lowerBound, of: file).suffix(4)) > 0
                }
                return !found
            }
            return found
        }
        var found: Set<CMPersistentTrackID> = []
        // Some fragments only say that a track has nothing for a while.
        var empty: Set<CMPersistentTrackID> = []
        var fragments = 0
        try forEachBox(in: whole) { fragment in
            guard fragment.type == "moof" else { return true }
            try forEachBox(in: fragment.content) { part in
                if part.type == "traf", let header = try content("tfhd", in: part.content) {
                    // After the version and flags.
                    let number = try MovieBox.number(read(8, at: header.lowerBound, of: file).suffix(4))
                    let id = CMPersistentTrackID(truncatingIfNeeded: number)
                    if withoutData.contains(id), !found.contains(id) {
                        if try hasSamples(part) { found.insert(id) } else { empty.insert(id) }
                    }
                }
                return true
            }
            fragments += 1
            // The sound may still start later.
            if fragments == fragmentsToRead { found.formUnion(empty) }
            return fragments < fragmentsToRead && found != withoutData
        }
        program.sound.formUnion(found)
        return program
    }

    /// Sound usually has data in each. Long files have thousands.
    private static let fragmentsToRead = 100

    // MARK: - Program streams

    /// The video and sound at the start of a program stream, as in MPG and VOB files. Nil for other files.
    private static func programStream(in file: some SeekableFile, startingWith beginning: [UInt8]) throws -> Program? {
        guard beginning.starts(with: [0, 0, 1, 0xBA]) else { return nil }
        let data = try read(lengthToRead, at: 0, of: file)
        var program = Program()
        func add(_ id: CMPersistentTrackID, isSound: Bool) {
            program.all.insert(id)
            if isSound { program.sound.insert(id) }
        }
        var offset = 0
        while offset + 14 <= data.count {
            guard data[offset] == 0, data[offset + 1] == 0, data[offset + 2] == 1, data[offset + 3] >= 0xBA else {
                offset += 1
                continue
            }
            let type = data[offset + 3]
            if type == 0xBA {
                // The header of a pack is shorter in MPEG-1.
                offset += data[offset + 4] & 0xC0 == 0x40 ? 14 + Int(data[offset + 13] & 7) : 12
                continue
            }
            switch type {
            case 0xC0...0xEF: add(CMPersistentTrackID(type), isSound: type < 0xE0)
            case 0xBD:
                // Discs use this for several streams, which the first byte after the header tells apart.
                let content = offset + 9 + Int(data[offset + 8])
                guard content < data.count else { break }
                switch data[content] {
                // AC-3, DTS, and PCM. The system numbers them like this, too.
                case 0x80...0x8F, 0xA0...0xA7:
                    add(CMPersistentTrackID(type) << 8 | CMPersistentTrackID(data[content]), isSound: true)
                // Such as subtitles.
                default: break
                }
            default: break
            }
            offset += 6 + number(at: offset + 4, of: data[...], bits: 16)
        }
        return program
    }

    // MARK: - Transport streams

    /// Enough for the tables and some sound at any usual data rate.
    private static let lengthToRead = 8 << 20

    /// The types of the boxes that movies start with.
    private static let movieStarts: Set = ["ftyp", "styp", "moov", "moof", "mdat", "wide", "free", "skip", "pnot", "uuid"]

    /// The programs of a transport stream, with the sound that is found at its start. Nil for other files.
    private static func streamPrograms(in file: some SeekableFile, startingWith beginning: [UInt8]) throws -> [Program]? {
        func packets(in beginning: [UInt8]) -> (start: Int, length: Int)? {
            // Camcorders and Blu-ray discs put four more bytes before each packet.
            for length in [188, 192] {
                let start = beginning.indices.first { hasPackets(5, at: $0, length: length, in: beginning) }
                if let start { return (start, length) }
            }
            return nil
        }
        // In streams, there may be more data before the first packet, even text.
        let isMovie = beginning.count >= 8 && movieStarts.contains(String(decoding: beginning[4..<8], as: UTF8.self))
        guard let found = try packets(in: beginning) ?? (isMovie ? nil : packets(in: read(1 << 16, at: 0, of: file)))
        else { return nil }
        return try programs(in: read(lengthToRead, at: 0, of: file), from: found.start, packetLength: found.length)
    }

    /// Whether this many packets in a row start here.
    private static func hasPackets(_ count: Int, at offset: Int, length: Int, in data: [UInt8]) -> Bool {
        (0..<count).allSatisfy { offset + $0 * length < data.count && data[offset + $0 * length] == 0x47 }
    }

    /// The last `bits` of the two bytes at `index`.
    private static func number(at index: Int, of bytes: ArraySlice<UInt8>, bits: Int) -> Int {
        (Int(bytes[index]) << 8 | Int(bytes[index + 1])) & (1 << bits - 1)
    }

    private static func programs(in data: [UInt8], from start: Int, packetLength: Int) -> [Program] {
        var tableIDs: Set<Int> = []
        var tables: [Int: [UInt8]] = [:]
        // Several can share an ID, and their tables may change.
        var programs: Set<Program> = []
        var heard: Set<CMPersistentTrackID> = []
        // Only MPEG sound has these stream IDs. FFmpeg lists it as private data in M2TS files.
        var heardAsMPEG: Set<CMPersistentTrackID> = []
        /// Reads those that are complete. One may follow right after another.
        func readTables(_ id: Int) {
            guard var rest = tables[id]?[...] else { return }
            // The rest is filled up with 0xFF.
            while rest.count >= 3, rest.first != 0xFF {
                // The length leaves out the first three bytes, but has a checksum of four.
                let length = 3 + number(at: rest.startIndex + 1, of: rest, bits: 12)
                guard rest.count >= length else { break }
                let table = Array(rest.prefix(max(0, length - 4)))[...]
                rest = rest.dropFirst(length)
                guard table.count >= 8 else { continue }
                if id == 0, table[0] == 0 {
                    for entry in stride(from: 8, through: table.count - 4, by: 4) where number(at: entry, of: table, bits: 16) != 0 {
                        tableIDs.insert(number(at: entry + 2, of: table, bits: 13))
                    }
                } else if id != 0, table[0] == 2 {
                    programs.insert(streams(in: table))
                }
            }
            tables[id] = rest.isEmpty || rest.first == 0xFF ? nil : Array(rest)
        }
        var offset = start
        while offset + 188 <= data.count {
            guard data[offset] == 0x47 else {
                // Some bytes may be gone, so the next packets can be anywhere, even before the end of the last one.
                let next = (max(start, offset - packetLength) + 1..<data.count)
                    .first { hasPackets(3, at: $0, length: packetLength, in: data) }
                guard let next else { break }
                offset = next
                continue
            }
            defer { offset += packetLength }
            let id = number(at: offset + 1, of: data[...], bits: 13)
            let isStart = data[offset + 1] & 0x40 != 0
            var content = offset + 4
            if data[offset + 3] & 0x20 != 0 { content += 1 + Int(data[content]) }
            guard data[offset + 3] & 0x10 != 0, content < offset + 188 else { continue }
            let payload = data[content..<offset + 188]

            if id == 0 || tableIDs.contains(id) {
                if isStart {
                    // The first byte tells where the next table starts. The end of the last one comes before.
                    let start = min(1 + Int(data[content]), payload.count)
                    tables[id]?.append(contentsOf: payload.dropFirst().prefix(start - 1))
                    readTables(id)
                    tables[id] = Array(payload.dropFirst(start))
                } else {
                    tables[id]?.append(contentsOf: payload)
                }
                readTables(id)
            } else if isStart, payload.count >= 4 {
                // Other data, such as marks for ads, may have the same types as sound.
                let first = Array(payload.prefix(4))
                let isMPEG = (0xC0...0xDF).contains(first[3])
                if first[..<3] == [0, 0, 1], isMPEG || [0xBD, 0xFD].contains(first[3]) {
                    heard.insert(CMPersistentTrackID(id))
                    if isMPEG { heardAsMPEG.insert(CMPersistentTrackID(id)) }
                }
            }
        }
        return programs.map {
            Program(all: $0.all, sound: $0.sound.intersection(heard).union($0.unknown.intersection(heardAsMPEG)))
        }
    }

    /// The streams that the table of a program lists.
    private static func streams(in table: ArraySlice<UInt8>) -> Program {
        var program = Program()
        guard table.count >= 12 else { return program }
        var offset = 12 + number(at: 10, of: table, bits: 12)
        while offset + 5 <= table.endIndex {
            let id = CMPersistentTrackID(number(at: offset + 1, of: table, bits: 13))
            let end = offset + 5 + number(at: offset + 3, of: table, bits: 12)
            guard end <= table.endIndex else { break }
            program.all.insert(id)
            if isSound(type: table[offset], descriptors: table[offset + 5..<end]) {
                program.sound.insert(id)
            } else if table[offset] == 0x06 {
                program.unknown.insert(id)
            }
            offset = end
        }
        return program
    }

    private static func isSound(type: UInt8, descriptors: ArraySlice<UInt8>) -> Bool {
        switch type {
        // MPEG, AAC, and what discs and broadcasts use for PCM, AC-3, DTS, and others. The last two are for commentaries.
        case 0x03, 0x04, 0x0F, 0x11, 0x1C, 0x2D, 0x80...0x8A, 0xA1, 0xA2: return true
        // Any private data: the descriptors tell, or else the stream IDs of the packets.
        case 0x06: break
        default: return false
        }
        var rest = descriptors
        while rest.count >= 2 {
            let tag = rest[rest.startIndex]
            let content = rest.dropFirst(2).prefix(Int(rest[rest.startIndex + 1]))
            switch tag {
            // AC-3, E-AC-3, DTS, and AAC.
            case 0x6A, 0x7A, 0x7B, 0x7C: return true
            case 0x05:
                let format = String(decoding: content.prefix(4), as: UTF8.self)
                if ["Opus", "AC-3", "EAC3", "AC-4", "BSSD", "DTS1", "DTS2", "DTS3"].contains(format) { return true }
            // AC-4 and DTS-HD, as extensions.
            case 0x7F: if let kind = content.first, [0x15, 0x0E].contains(kind) { return true }
            default: break
            }
            rest = rest.dropFirst(2 + content.count)
        }
        return false
    }
}
