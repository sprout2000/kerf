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
        var folder = try FileManager.default.url(for: .itemReplacementDirectory, in: .userDomainMask,
                                                 appropriateFor: target.appendingPathComponent(url.lastPathComponent),
                                                 create: true)
        // If the volume has no other place for it, the system makes a visible folder next to the video.
        if folder.deletingLastPathComponent().resolvingSymlinksInPath().path == target.path {
            try? FileManager.default.removeItem(at: folder)
            folder = target.appendingPathComponent(".kerf-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        }
        do {
            try Data(launch.utf8).write(to: Self.marker(in: folder))
        } catch {
            // It couldn't be recognized after a crash.
            try? FileManager.default.removeItem(at: folder)
            throw error
        }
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

    /// Removes the folder with its contents, and forgets it unless that failed. Then it counts as left behind,
    /// even in this launch. `location` is where the folder is now, as far as that's known.
    func remove(_ folder: URL, at location: URL) {
        var location = location
        let entry = entry(for: folder)
        if Self.isMissing(location), let entry {
            location = Self.location(of: folder, entry: entry) ?? location
        }
        let marker = Self.marker(in: location)
        // The marker goes last: without it, the next launch wouldn't remove what is left.
        let items = try? FileManager.default.contentsOfDirectory(at: location, includingPropertiesForKeys: nil)
        var isEmpty = items != nil
        for item in items ?? [] where item.lastPathComponent != marker.lastPathComponent {
            do { try FileManager.default.removeItem(at: item) } catch { isEmpty = false }
        }
        if isEmpty { try? FileManager.default.removeItem(at: location) }
        if Self.isMissing(location) {
            forget(folder, at: location)
        } else if isEmpty, Self.isMissing(marker), let launch = entry?["launch"] as? String {
            // A cancelled session can still create its file late.
            try? Data(launch.utf8).write(to: marker)
        }
        if var entry = self.entry(for: folder) {
            entry["isFinished"] = true
            defaults.set(entry, forKey: Self.keyPrefix + folder.path)
        }
    }

    /// Like `remove`, but only if `make` made the folder for this entry: nothing else may be removed because
    /// of what the defaults say. The name doesn't tell, as it can depend on the language.
    func removeLeftover(_ folder: URL) {
        // An export may have started to use the same path in the meantime.
        guard let entry = entry(for: folder), !isInUse(entry, by: Self.isOtherCopyRunning),
              let location = Self.location(of: folder, entry: entry)
        else { return }
        let marker = Self.marker(in: location)
        if Self.isMarker(marker, of: entry) {
            remove(folder, at: location)
        } else if Self.isMissing(marker) || (try? Data(contentsOf: marker)) != nil {
            // Gone, or of another export, such as one from another Mac to a shared disk.
            forget(folder, at: location)
        }
    }

    private static func isMarker(_ marker: URL, of entry: [String: Any]) -> Bool {
        guard let launch = entry["launch"] as? String else { return false }
        return (try? Data(contentsOf: marker)) == Data(launch.utf8)
    }

    /// Where the folder is now: its disk may have been renamed, or be mounted somewhere else. Nil if
    /// it isn't found there. It may still exist then, as a copy of a disk can have the same UUID.
    private static func location(of folder: URL, entry: [String: Any]) -> URL? {
        let volume = entry["volume"] as? String
        let isInPlace = volume == nil || volume == self.volume(of: folder)
        if isInPlace, isMarker(marker(in: folder), of: entry) { return folder }
        // Even if a volume with the same UUID is in place, that can be a copy.
        if let volume, let path = entry["pathOnVolume"] as? String,
           let found = mountedVolumes(identifiedBy: volume).lazy
            .map({ $0.appendingPathComponent(path, isDirectory: true) })
            // A newer export may be using the same path there.
            .first(where: { isMarker(marker(in: $0), of: entry) }) { return found }
        return isInPlace ? folder : nil
    }

    /// Unlike `FileManager`, this asks no volume on the network for its properties: it may not respond.
    private static func mountedVolumes(identifiedBy id: String) -> [URL] {
        var list: UnsafeMutablePointer<statfs>?
        let count = getmntinfo_r_np(&list, MNT_NOWAIT)
        defer { free(list) }
        return UnsafeBufferPointer(start: list, count: Int(max(0, count))).compactMap { volume in
            let url = URL(fileURLWithPath: volume.mountPath, isDirectory: true)
            if let address = volume.networkAddress { return address == id ? url : nil }
            let uuid = (try? url.resourceValues(forKeys: [.volumeUUIDStringKey]))?.volumeUUIDString
            return uuid == id ? url : nil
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

    private func isInUse(_ entry: [String: Any], by isOtherCopy: (pid_t) -> Bool) -> Bool {
        if entry["isFinished"] as? Bool == true { return false }
        if entry["launch"] as? String == launch { return true }
        // Damaged defaults may have a number that can't be a process: then the cast fails.
        return (entry["process"] as? pid_t).map(isOtherCopy) ?? false
    }

    /// Removes the folders that are no longer in use, each on its own queue: its volume may not respond.
    func removeLeftovers() {
        for folder in leftovers() {
            DispatchQueue(label: "WorkFolders", qos: .utility).async { removeLeftover(folder) }
        }
    }

    /// The folders that are no longer in use.
    func leftovers(isInUse: (pid_t) -> Bool = isOtherCopyRunning) -> [URL] {
        defaults.dictionaryRepresentation().compactMap { key, value in
            guard key.hasPrefix(Self.keyPrefix), let entry = value as? [String: Any],
                  !self.isInUse(entry, by: isInUse) else { return nil }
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
        // Both in the same form: one could start with /private, and the other without.
        guard let values = try? folder.resourceValues(forKeys: [.volumeURLKey, .canonicalPathKey]),
              let path = values.canonicalPath,
              let root = try? values.volume?.resourceValues(forKeys: [.canonicalPathKey]).canonicalPath,
              root != "/", path.hasPrefix(root + "/")
        else { return nil }
        return String(path.dropFirst(root.count + 1))
    }

    /// Identifies the volume the folder is on, or would be on if it's gone.
    static func volume(of folder: URL) -> String? {
        var url = folder
        while !FileManager.default.fileExists(atPath: url.path), url.pathComponents.count > 1 {
            url.deleteLastPathComponent()
        }
        // Another server's volume can have the same name, and so the same place.
        var volume = statfs()
        if statfs(url.path, &volume) == 0, let address = volume.networkAddress { return address }
        // Not every volume has a UUID.
        let values = try? url.resourceValues(forKeys: [.volumeUUIDStringKey, .volumeURLKey])
        return values?.volumeUUIDString ?? values?.volume?.path
    }
}

private extension statfs {
    /// What was mounted, such as `//user@server/share`. Nil for local volumes.
    var networkAddress: String? {
        guard f_flags & UInt32(MNT_LOCAL) == 0 else { return nil }
        return withUnsafeBytes(of: f_mntfromname) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
    }
}
