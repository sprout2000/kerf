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
        let programs = (try? streamPrograms(in: file) ?? [movieTracks(in: file, besides: tracks, isCancelled: isCancelled)]) ?? []
        // The system only lists the tracks of one program of a stream. Its track IDs are those in the file.
        return programs.contains { program in
            !tracks.isEmpty && tracks.isSubset(of: program.all) && !program.sound.isSubset(of: tracks)
        }
    }

    private struct Program: Hashable {
        var all: Set<CMPersistentTrackID> = []
        var sound: Set<CMPersistentTrackID> = []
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

        var found: Set<CMPersistentTrackID> = []
        var fragments = 0
        try forEachBox(in: whole) { fragment in
            guard fragment.type == "moof" else { return true }
            try forEachBox(in: fragment.content) { part in
                if part.type == "traf", let header = try content("tfhd", in: part.content) {
                    // After the version and flags.
                    let id = try MovieBox.number(read(8, at: header.lowerBound, of: file).suffix(4))
                    found.insert(CMPersistentTrackID(truncatingIfNeeded: id))
                }
                return true
            }
            fragments += 1
            return fragments < fragmentsToRead && !withoutData.isSubset(of: found)
        }
        program.sound.formUnion(withoutData.intersection(found))
        return program
    }

    /// Sound usually has data in each. Long files have thousands.
    private static let fragmentsToRead = 100

    // MARK: - Transport streams

    /// Enough for the tables and some sound at any usual data rate.
    private static let lengthToRead = 8 << 20

    /// The programs of a transport stream, with the sound that is found at its start. Nil for other files.
    private static func streamPrograms(in file: some SeekableFile) throws -> [Program]? {
        let beginning = try read(1024, at: 0, of: file)
        // Camcorders and Blu-ray discs put four more bytes before each packet.
        for length in [188, 192] {
            let start = (0..<length).first { start in
                (0..<5).allSatisfy { start + $0 * length < beginning.count && beginning[start + $0 * length] == 0x47 }
            }
            if let start { return try programs(in: read(lengthToRead, at: 0, of: file), from: start, packetLength: length) }
        }
        return nil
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
        for offset in stride(from: start, through: data.count - 188, by: packetLength) where data[offset] == 0x47 {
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
                if first[..<3] == [0, 0, 1], (0xC0...0xDF).contains(first[3]) || [0xBD, 0xFD].contains(first[3]) {
                    heard.insert(CMPersistentTrackID(id))
                }
            }
        }
        return programs.map { Program(all: $0.all, sound: $0.sound.intersection(heard)) }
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
            if isSound(type: table[offset], descriptors: table[offset + 5..<end]) { program.sound.insert(id) }
            offset = end
        }
        return program
    }

    private static func isSound(type: UInt8, descriptors: ArraySlice<UInt8>) -> Bool {
        switch type {
        // MPEG, AAC, and what discs and broadcasts use for PCM, AC-3, DTS, and others.
        case 0x03, 0x04, 0x0F, 0x11, 0x1C, 0x2D, 0x80...0x8A: return true
        // Any private data: only the descriptors tell.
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
