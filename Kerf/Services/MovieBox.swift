import Foundation

/// What is needed of a `FileHandle` to look something up in a file. Tests count what is read.
protocol SeekableFile {
    func seek(toOffset offset: UInt64) throws
    func seekToEnd() throws -> UInt64
    func read(upToCount count: Int) throws -> Data?
}

extension FileHandle: SeekableFile {}

/// Where a part of a movie file is, and what it holds.
struct MovieBox {
    let type: String
    let size: UInt64
    let content: Range<UInt64>

    /// Only reads its header. Nil if that is damaged, or if the box goes on after `end`.
    init?(at offset: UInt64, before end: UInt64, of file: some SeekableFile) throws {
        // A box starts with its size and type. Size 1 means a 64-bit size follows the type,
        // 0 that the box goes on to the end of the file.
        try file.seek(toOffset: offset)
        let start = try file.read(upToCount: 16) ?? Data()
        guard start.count >= 8 else { return nil }
        var size = Self.number(start.prefix(4)), header: UInt64 = 8
        if size == 1 { (size, header) = (Self.number(start.dropFirst(8)), 16) }
        if size == 0 { size = end - offset }
        guard size >= header, size <= end - offset else { return nil }
        type = String(decoding: start.dropFirst(4).prefix(4), as: UTF8.self)
        self.size = size
        content = offset + header..<offset + size
    }

    static func number(_ bytes: some Sequence<UInt8>) -> UInt64 { bytes.reduce(0) { $0 << 8 | UInt64($1) } }
}

/// Everything in a movie file but its media data, which can be many gigabytes.
struct MovieHeaderBackup {
    private var parts: [(offset: UInt64, data: Data)] = []
    private let fileSize: UInt64

    init(of file: URL) throws {
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        fileSize = try handle.seekToEnd()
        var offset: UInt64 = 0
        while offset < fileSize {
            guard let box = try MovieBox(at: offset, before: fileSize, of: handle) else {
                throw CocoaError(.fileReadCorruptFile)
            }
            try handle.seek(toOffset: offset)
            let length = Int(box.type == "mdat" ? min(box.size, 16) : box.size)
            let data = try handle.read(upToCount: length) ?? Data()
            guard data.count == length else { throw CocoaError(.fileReadCorruptFile) }
            parts.append((offset, data))
            offset += box.size
        }
    }

    func restore(to file: URL) throws {
        let handle = try FileHandle(forWritingTo: file)
        defer { try? handle.close() }
        for part in parts {
            try handle.seek(toOffset: part.offset)
            try handle.write(contentsOf: part.data)
        }
        try handle.truncate(atOffset: fileSize)
        // Network drives may only tell now that writing failed.
        try handle.close()
    }
}
