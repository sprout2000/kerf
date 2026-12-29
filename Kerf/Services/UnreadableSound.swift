import AVFoundation

/// Finds sound that macOS can't read, such as MP3 in MP4 files or DTS. The system doesn't list its tracks, so they would
/// be missing from exports without a word.
enum UnreadableSound {
    /// Whether the file has sound that isn't among the tracks that the system lists. False if that isn't clear.
    static func exists(in file: URL, besides tracks: Set<CMPersistentTrackID>) -> Bool {
        guard let handle = try? FileHandle(forReadingFrom: file) else { return false }
        defer { try? handle.close() }
        let programs = (try? streamPrograms(in: handle) ?? [movieTracks(in: handle)]) ?? []
        // The system only lists the tracks of one program of a stream. Its track IDs are those in the file.
        return programs.contains { program in
            !tracks.isEmpty && tracks.isSubset(of: program.all) && !program.sound.isSubset(of: tracks)
        }
    }

    private struct Program {
        var all: Set<CMPersistentTrackID> = []
        var sound: Set<CMPersistentTrackID> = []
    }

    // MARK: - Movies

    private typealias Box = (type: String, content: Range<UInt64>)

    private static func number(_ bytes: some Sequence<UInt8>) -> UInt64 { bytes.reduce(0) { $0 << 8 | UInt64($1) } }

    /// Only reads what is needed, as the tables of long videos are large.
    private static func read(_ count: Int, at offset: UInt64, of file: FileHandle) throws -> [UInt8] {
        try file.seek(toOffset: offset)
        return [UInt8](try file.read(upToCount: count) ?? Data())
    }

    /// Up to the first one that is damaged. See `MovieHeaderBackup` for how a box starts.
    private static func boxes(in range: Range<UInt64>, of file: FileHandle) throws -> [Box] {
        var boxes: [Box] = []
        var offset = range.lowerBound
        while range.upperBound - offset >= 8 {
            let start = try read(16, at: offset, of: file)
            guard start.count >= 8 else { break }
            var size = number(start[..<4]), header: UInt64 = 8
            if size == 1 { (size, header) = (number(start[8...]), 16) }
            if size == 0 { size = range.upperBound - offset }
            guard size >= header, size <= range.upperBound - offset else { break }
            boxes.append((String(decoding: start[4..<8], as: UTF8.self), offset + header..<offset + size))
            offset += size
        }
        return boxes
    }

    private static func movieTracks(in file: FileHandle) throws -> Program {
        func content(_ path: String..., in box: Range<UInt64>) throws -> Range<UInt64>? {
            var range = box
            for type in path {
                guard let next = try boxes(in: range, of: file).first(where: { $0.type == type }) else { return nil }
                range = next.content
            }
            return range
        }
        var program = Program()
        guard let movie = try content("moov", in: 0..<file.seekToEnd()) else { return program }
        let parts = try boxes(in: movie, of: file)
        let isFragmented = parts.contains { $0.type == "mvex" }
        for track in parts where track.type == "trak" {
            guard let header = try content("tkhd", in: track.content),
                  let handler = try content("mdia", "hdlr", in: track.content) else { continue }
            // Version 1 has longer dates before the ID.
            let start = try read(24, at: header.lowerBound, of: file)
            guard start.count == 24 else { continue }
            let id = CMPersistentTrackID(truncatingIfNeeded: number(start[0] == 1 ? start[20..<24] : start[12..<16]))
            program.all.insert(id)
            guard try read(12, at: handler.lowerBound, of: file).suffix(4) == Array("soun".utf8)[...] else { continue }
            // Nothing is lost with an empty track. Those of fragmented files are described elsewhere.
            if !isFragmented, let sizes = try content("mdia", "minf", "stbl", "stsz", in: track.content),
               try number(read(12, at: sizes.lowerBound, of: file).suffix(4)) == 0 { continue }
            program.sound.insert(id)
        }
        return program
    }

    // MARK: - Transport streams

    /// Enough for the tables and some sound at any usual data rate.
    private static let lengthToRead = 8 << 20

    /// The programs of a transport stream, with the sound that is found at its start. Nil for other files.
    private static func streamPrograms(in file: FileHandle) throws -> [Program]? {
        let data = try read(lengthToRead, at: 0, of: file)
        // Camcorders and Blu-ray discs put four more bytes before each packet.
        for length in [188, 192] {
            let start = (0..<length).first { start in
                (0..<5).allSatisfy { start + $0 * length < data.count && data[start + $0 * length] == 0x47 }
            }
            if let start { return programs(in: data, from: start, packetLength: length) }
        }
        return nil
    }

    private static func programs(in data: [UInt8], from start: Int, packetLength: Int) -> [Program] {
        var tableIDs: Set<Int> = []
        var tables: [Int: [UInt8]] = [:]
        var programs: [Int: (all: Set<Int>, sound: Set<Int>)] = [:]
        var heard: Set<Int> = []
        for offset in stride(from: start, through: data.count - 188, by: packetLength) where data[offset] == 0x47 {
            let id = Int(data[offset + 1] & 0x1F) << 8 | Int(data[offset + 2])
            let isStart = data[offset + 1] & 0x40 != 0
            var content = offset + 4
            if data[offset + 3] & 0x20 != 0 { content += 1 + Int(data[content]) }
            guard data[offset + 3] & 0x10 != 0, content < offset + 188 else { continue }
            let payload = data[content..<offset + 188]

            if id == 0 || tableIDs.contains(id) {
                if isStart {
                    tables[id] = Array(payload.dropFirst(1 + Int(payload.first ?? 0)))
                } else {
                    tables[id]?.append(contentsOf: payload)
                }
                // The length leaves out the first three bytes, but has a checksum of four.
                guard let table = tables[id], table.count >= 3 else { continue }
                let end = 3 + (Int(table[1] & 0x0F) << 8 | Int(table[2])) - 4
                guard end >= 8, table.count >= end else { continue }
                tables[id] = nil
                if id == 0, table[0] == 0 {
                    for entry in stride(from: 8, through: end - 4, by: 4) where number(table[entry..<entry + 2]) != 0 {
                        tableIDs.insert(Int(table[entry + 2] & 0x1F) << 8 | Int(table[entry + 3]))
                    }
                } else if id != 0, table[0] == 2 {
                    programs[id] = streams(in: table[..<end])
                }
            } else if isStart, payload.count >= 4 {
                // Other data, such as marks for ads, may have the same types as sound.
                let first = Array(payload.prefix(4))
                if first[..<3] == [0, 0, 1], (0xC0...0xDF).contains(first[3]) || [0xBD, 0xFD].contains(first[3]) {
                    heard.insert(id)
                }
            }
        }
        return programs.values.map { program in
            Program(all: Set(program.all.map(CMPersistentTrackID.init)),
                    sound: Set(program.sound.intersection(heard).map(CMPersistentTrackID.init)))
        }
    }

    /// The streams that the table of a program lists.
    private static func streams(in table: ArraySlice<UInt8>) -> (all: Set<Int>, sound: Set<Int>) {
        var all: Set<Int> = [], sound: Set<Int> = []
        guard table.count >= 12 else { return (all, sound) }
        var offset = 12 + (Int(table[10] & 0x0F) << 8 | Int(table[11]))
        while offset + 5 <= table.endIndex {
            let id = Int(table[offset + 1] & 0x1F) << 8 | Int(table[offset + 2])
            let end = offset + 5 + (Int(table[offset + 3] & 0x0F) << 8 | Int(table[offset + 4]))
            guard end <= table.endIndex else { break }
            all.insert(id)
            if isSound(type: table[offset], descriptors: table[offset + 5..<end]) { sound.insert(id) }
            offset = end
        }
        return (all, sound)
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
            default: break
            }
            rest = rest.dropFirst(2 + content.count)
        }
        return false
    }
}
