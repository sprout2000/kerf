import Foundation
import os

/// A file or folder that is found again after its disk was renamed, which usually changes where the
/// disk is mounted. It's kept open for that, in a way that doesn't stop the disk from being ejected.
///
/// Creating one and using it can block for long if the disk doesn't respond.
final class FollowedItem: Sendable {
    private let original: URL
    private let descriptor: Int32
    /// Without links, and empty for the disk itself. Nil if it isn't known, or on the startup disk, which
    /// stays where it is.
    private let pathOnDisk: String?
    /// Without links, for an item on the startup disk. A link to it can be on a disk that is renamed.
    private let fixedURL: URL?
    private let lastURL: OSAllocatedUnfairLock<URL>

    init(_ url: URL) {
        original = url
        lastURL = OSAllocatedUnfairLock(initialState: url)
        var descriptor = open(url.path, O_EVTONLY | O_CLOEXEC)
        // Files can still be added to some folders that can't be read.
        if descriptor < 0, errno == EACCES { descriptor = open(url.path, O_EVTONLY | O_SEARCH | O_CLOEXEC) }
        self.descriptor = descriptor
        let place = descriptor < 0 ? nil : Self.onceRenamed { Self.place(of: descriptor) }
        pathOnDisk = place?.pathOnDisk
        fixedURL = place?.fixedPath.map { URL(fileURLWithPath: $0, isDirectory: url.hasDirectoryPath) }
    }

    /// Where an open file is: either within its disk, or on the startup disk. Nil if that isn't clear, as while the
    /// disk is renamed.
    private static func place(of descriptor: Int32) -> (pathOnDisk: String?, fixedPath: String?)? {
        guard let disk = disk(of: descriptor), let path = path(of: descriptor) else { return nil }
        if path == disk { return ("", nil) }
        if let rest = path.dropping(prefix: disk + "/") { return ("/" + rest, nil) }
        // On the startup disk, paths don't start with where it's mounted.
        var item = stat(), root = stat()
        guard fstat(descriptor, &item) == 0, stat(disk, &root) == 0, item.st_dev == root.st_dev else { return nil }
        return (nil, path)
    }

    /// Tries again for a moment while there's no result: a disk that is being renamed is at neither place, and the
    /// system still tells the old one.
    private static func onceRenamed<Result>(_ find: () -> Result?) -> Result? {
        for _ in 0..<10 {
            if let result = find() { return result }
            usleep(2000)
        }
        return find()
    }

    deinit {
        guard descriptor >= 0 else { return }
        // This can be the main thread.
        DispatchQueue(label: "FollowedItem", qos: .utility).async { [descriptor] in close(descriptor) }
    }

    /// Where it is now, or was last if its disk was disconnected: another one may be at the first place by
    /// then. It's only followed with its disk, not if it was moved itself.
    var url: URL {
        let url = if isAt(original) {
            original
        } else if let fixedURL, isAt(fixedURL) {
            fixedURL
        } else if let pathOnDisk {
            place(onDisk: pathOnDisk)
        } else {
            original
        }
        lastURL.withLock { $0 = url }
        return url
    }

    private func place(onDisk path: String) -> URL {
        var place = lastKnownURL
        return Self.onceRenamed {
            guard let disk = Self.disk(of: descriptor) else { return place }
            place = URL(fileURLWithPath: disk + path, isDirectory: original.hasDirectoryPath)
            return isAt(place) ? place : nil
        } ?? place
    }

    /// Where it was when it was last used. This never blocks.
    var lastKnownURL: URL { lastURL.withLock { $0 } }

    /// Like `url`, but also follows the item if it or a folder it's in was moved.
    var movedURL: URL {
        guard let path = Self.path(of: descriptor) else { return url }
        return URL(fileURLWithPath: path, isDirectory: original.hasDirectoryPath)
    }

    /// The size of the file that was opened, even if another one has replaced it. Nil if it can't be read.
    var size: UInt64? {
        var item = stat()
        return fstat(descriptor, &item) == 0 ? UInt64(max(0, item.st_size)) : nil
    }

    /// The same as `url`, without blocking the caller's thread.
    var currentURL: URL {
        get async throws { try await BlockingIO.runToEnd { self.url } }
    }

    /// Does the work again if it failed as the disk was renamed meanwhile.
    func whereItIs<Output>(_ work: (URL) throws -> Output) throws -> Output {
        while true {
            let url = url
            do {
                return try work(url)
            } catch {
                if self.url == url { throw error }
            }
        }
    }

    /// Another disk may have taken the place.
    private func isAt(_ url: URL) -> Bool {
        var item = stat(), found = stat()
        return fstat(descriptor, &item) == 0 && stat(url.path, &found) == 0
            && item.st_dev == found.st_dev && item.st_ino == found.st_ino
    }

    private static func path(of descriptor: Int32) -> String? {
        var buffer = [CChar](repeating: 0, count: Int(PATH_MAX))
        return fcntl(descriptor, F_GETPATH, &buffer) == 0 ? buffer.withUnsafeBytes(String.init(nullTerminated:)) : nil
    }

    /// Where the disk of an open file is mounted.
    private static func disk(of descriptor: Int32) -> String? {
        var volume = statfs()
        return fstatfs(descriptor, &volume) == 0 ? volume.mountPath : nil
    }
}

extension statfs {
    /// Where the volume is mounted.
    var mountPath: String { Self.string(f_mntonname) }

    /// What was mounted, such as `//user@server/share`. Nil for local volumes.
    var networkAddress: String? { f_flags & UInt32(MNT_LOCAL) == 0 ? Self.string(f_mntfromname) : nil }

    private static func string<Characters>(_ characters: Characters) -> String {
        withUnsafeBytes(of: characters, String.init(nullTerminated:))
    }
}

extension URL {
    /// Of the disk with an existing file or folder, or with what a link leads to. Can block for long.
    var diskUUID: String? {
        // A new URL, as they remember their values.
        let item = URL(fileURLWithPath: resolvingSymlinksInPath().path)
        return try? item.resourceValues(forKeys: [.volumeUUIDStringKey]).volumeUUIDString
    }

    /// The path of an existing file or folder within its volume. Nil on the startup disk, which doesn't move.
    var pathOnVolume: String? {
        // Both in the same form: one could start with /private, and the other without.
        guard let values = try? resourceValues(forKeys: [.volumeURLKey, .canonicalPathKey]),
              let path = values.canonicalPath,
              let root = try? values.volume?.resourceValues(forKeys: [.canonicalPathKey]).canonicalPath,
              root != "/"
        else { return nil }
        return path.dropping(prefix: root + "/")
    }
}

private extension String {
    /// What follows `prefix`, or nil if it starts otherwise. Unlike `hasPrefix`, this also works if the rest
    /// starts with a combining character, which counts as one with the slash before it.
    func dropping(prefix: String) -> String? {
        utf8.starts(with: prefix.utf8) ? String(decoding: utf8.dropFirst(prefix.utf8.count), as: UTF8.self) : nil
    }
}

extension String {
    /// The text up to the first zero, as system calls write it into a buffer.
    init(nullTerminated bytes: UnsafeRawBufferPointer) {
        self.init(decoding: bytes.prefix { $0 != 0 }, as: UTF8.self)
    }
}
