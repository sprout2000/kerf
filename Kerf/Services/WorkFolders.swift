import AppKit

/// The temporary folders exports write to. They are remembered while in use, so that the next launch
/// can remove those left behind by a crash: on other volumes than the startup disk, unfinished
/// videos could otherwise stay for good in a hidden folder.
struct WorkFolders {
    var defaults = UserDefaults.standard
    /// Tells the folders of this launch from those of earlier ones. The process ID doesn't: it can be
    /// the same again.
    var launch = currentLaunch

    private static let currentLaunch = UUID().uuidString

    /// Followed by the path of the folder. With a key for each folder, several copies of the app
    /// don't overwrite each other's.
    private static let keyPrefix = "exportFolder "

    /// Creates a temporary folder on the volume `url` is on. The system doesn't follow a
    /// symbolic link to another volume by itself.
    func make(for url: URL) throws -> URL {
        let target = url.deletingLastPathComponent().resolvingSymlinksInPath()
        let folder = try FileManager.default.url(for: .itemReplacementDirectory, in: .userDomainMask,
                                                 appropriateFor: target.appendingPathComponent(url.lastPathComponent),
                                                 create: true)
        try? Data(launch.utf8).write(to: Self.marker(in: folder))
        remember(folder, volume: Self.volume(of: folder))
        return folder
    }

    /// Remembers that this process uses the folder.
    func remember(_ folder: URL, volume: String?) {
        var entry: [String: Any] = ["process": Int(getpid()), "launch": launch]
        entry["volume"] = volume
        entry["pathOnVolume"] = Self.pathOnVolume(of: folder)
        defaults.set(entry, forKey: Self.keyPrefix + folder.path)
    }

    /// Removes the folder with its contents, and forgets it unless that failed.
    func remove(_ folder: URL) {
        remove(folder, at: folder)
    }

    /// `location` is where the folder is now, as far as that's known.
    func remove(_ folder: URL, at location: URL) {
        var location = location
        if Self.isMissing(location), let entry = entry(for: folder) {
            location = Self.location(of: folder, entry: entry) ?? location
        }
        let marker = Self.marker(in: location)
        do {
            // The marker goes last: without it, the next launch wouldn't remove what is left.
            for item in try FileManager.default.contentsOfDirectory(at: location, includingPropertiesForKeys: nil)
            where item.lastPathComponent != marker.lastPathComponent {
                try FileManager.default.removeItem(at: item)
            }
            try FileManager.default.removeItem(at: location)
        } catch {}
        if Self.isMissing(location) { forget(folder, at: location) }
    }

    /// Like `remove`, but only if `make` made the folder: nothing else may be removed because of what
    /// the defaults say. The name doesn't tell, as it can depend on the language.
    func removeLeftover(_ folder: URL) {
        // An export may have started to use the same path in the meantime.
        guard let entry = entry(for: folder), !isOfThisLaunch(entry),
              let location = Self.location(of: folder, entry: entry)
        else { return }
        let marker = Self.marker(in: location)
        if FileManager.default.fileExists(atPath: marker.path) {
            remove(folder, at: location)
        } else if Self.isMissing(marker) {
            forget(folder, at: location)
        }
    }

    /// Where the folder is now: its disk may have been renamed, or be mounted somewhere else. Nil if
    /// it isn't found there. It may still exist then, as a copy of a disk can have the same UUID.
    private static func location(of folder: URL, entry: [String: Any]) -> URL? {
        guard let volume = entry["volume"] as? String, volume != self.volume(of: folder) else { return folder }
        guard let path = entry["pathOnVolume"] as? String, let launch = entry["launch"] as? String else { return nil }
        return localVolumes().lazy
            .filter { (try? $0.resourceValues(forKeys: [.volumeUUIDStringKey]))?.volumeUUIDString == volume }
            .map { $0.appendingPathComponent(path, isDirectory: true) }
            // A newer export may be using the same path there.
            .first { (try? Data(contentsOf: marker(in: $0))) == Data(launch.utf8) }
    }

    /// Unlike `FileManager`, this asks no volume for its properties: one on the network may not respond.
    private static func localVolumes() -> [URL] {
        var list: UnsafeMutablePointer<statfs>?
        let count = getmntinfo_r_np(&list, MNT_NOWAIT)
        defer { free(list) }
        return UnsafeBufferPointer(start: list, count: Int(max(0, count))).compactMap { volume in
            guard volume.f_flags & UInt32(MNT_LOCAL) != 0 else { return nil }
            let path = withUnsafeBytes(of: volume.f_mntonname) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
            return URL(fileURLWithPath: path, isDirectory: true)
        }
    }

    /// Unlike `!fileExists`, this is false if the volume can't be read right now.
    private static func isMissing(_ url: URL) -> Bool {
        do {
            _ = try FileManager.default.attributesOfItem(atPath: url.path)
            return false
        } catch {
            return (error as? CocoaError)?.code == .fileReadNoSuchFile
        }
    }

    /// Does nothing without the folder's disk, or with another one in its place: then the folder only
    /// seems to be gone.
    private func forget(_ folder: URL, at location: URL) {
        let volume = entry(for: folder)?["volume"] as? String
        if volume == nil || volume == Self.volume(of: location) {
            defaults.removeObject(forKey: Self.keyPrefix + folder.path)
        }
    }

    private func entry(for folder: URL) -> [String: Any]? {
        defaults.dictionary(forKey: Self.keyPrefix + folder.path)
    }

    private func isOfThisLaunch(_ entry: [String: Any]) -> Bool { entry["launch"] as? String == launch }

    /// Removes the folders that are no longer in use, each on its own queue: its volume may not respond.
    func removeLeftovers() {
        for folder in leftovers() {
            DispatchQueue(label: "WorkFolders", qos: .utility).async { removeLeftover(folder) }
        }
    }

    /// The folders that are no longer in use.
    func leftovers(isInUse: (pid_t) -> Bool = isOtherCopyRunning) -> [URL] {
        defaults.dictionaryRepresentation().compactMap { key, value in
            guard key.hasPrefix(Self.keyPrefix), let entry = value as? [String: Any], !isOfThisLaunch(entry)
            else { return nil }
            // Damaged defaults may have a number that can't be a process: then the cast fails.
            if let process = entry["process"] as? pid_t, isInUse(process) { return nil }
            return URL(fileURLWithPath: String(key.dropFirst(Self.keyPrefix.count)), isDirectory: true)
        }
    }

    /// The process may be another app by now, or even this one.
    private static func isOtherCopyRunning(_ process: pid_t) -> Bool {
        process != getpid()
            && NSRunningApplication(processIdentifier: process)?.bundleIdentifier == Bundle.main.bundleIdentifier
    }

    private static func marker(in folder: URL) -> URL { folder.appendingPathComponent(".kerf-export") }

    /// The path of an existing folder within its volume. Not for the startup disk, which doesn't move.
    private static func pathOnVolume(of folder: URL) -> String? {
        guard let root = try? folder.resourceValues(forKeys: [.volumeURLKey]).volume?.path, root != "/",
              folder.path.hasPrefix(root + "/")
        else { return nil }
        return String(folder.path.dropFirst(root.count + 1))
    }

    /// Identifies the volume the folder is on, or would be on if it's gone.
    static func volume(of folder: URL) -> String? {
        var url = folder
        while !FileManager.default.fileExists(atPath: url.path), url.pathComponents.count > 1 {
            url.deleteLastPathComponent()
        }
        // Not every volume has a UUID.
        let values = try? url.resourceValues(forKeys: [.volumeUUIDStringKey, .volumeURLKey])
        return values?.volumeUUIDString ?? values?.volume?.path
    }
}
