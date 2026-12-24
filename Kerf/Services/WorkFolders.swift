import AppKit

/// The temporary folders exports write to. They are remembered while in use, so that the next launch
/// can remove those left behind by a crash: on other volumes than the startup disk, unfinished
/// videos could otherwise stay for good in a hidden folder.
struct WorkFolders {
    var defaults = UserDefaults.standard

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
        try? Data().write(to: Self.marker(in: folder))
        remember(folder, volume: Self.volume(of: folder))
        return folder
    }

    /// Remembers that this process uses the folder.
    func remember(_ folder: URL, volume: String?) {
        var entry: [String: Any] = ["process": Int(getpid())]
        entry["volume"] = volume
        defaults.set(entry, forKey: Self.keyPrefix + folder.path)
    }

    /// Removes the folder with its contents, and forgets it unless that failed.
    func remove(_ folder: URL) {
        let marker = Self.marker(in: folder)
        do {
            // The marker goes last: without it, the next launch wouldn't remove what is left.
            for item in try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
            where item.lastPathComponent != marker.lastPathComponent {
                try FileManager.default.removeItem(at: item)
            }
            try FileManager.default.removeItem(at: folder)
        } catch {}
        if Self.isMissing(folder) { forget(folder) }
    }

    /// Like `remove`, but only if `make` made the folder: nothing else may be removed because of what
    /// the defaults say. The name doesn't tell, as it can depend on the language.
    func removeLeftover(_ folder: URL) {
        let marker = Self.marker(in: folder)
        if FileManager.default.fileExists(atPath: marker.path) {
            remove(folder)
        } else if Self.isMissing(marker) {
            forget(folder)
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
    private func forget(_ folder: URL) {
        let key = Self.keyPrefix + folder.path
        let volume = defaults.dictionary(forKey: key)?["volume"] as? String
        if volume == nil || volume == Self.volume(of: folder) { defaults.removeObject(forKey: key) }
    }

    /// The folders that are no longer in use. Only for the launch: later, those of this process are.
    func leftovers(isInUse: (pid_t) -> Bool = isOtherCopyRunning) -> [URL] {
        defaults.dictionaryRepresentation().compactMap { key, value in
            guard key.hasPrefix(Self.keyPrefix), let process = (value as? [String: Any])?["process"] as? Int,
                  !isInUse(pid_t(process))
            else { return nil }
            return URL(fileURLWithPath: String(key.dropFirst(Self.keyPrefix.count)), isDirectory: true)
        }
    }

    /// The process may be another app by now, or even this one.
    private static func isOtherCopyRunning(_ process: pid_t) -> Bool {
        process != getpid()
            && NSRunningApplication(processIdentifier: process)?.bundleIdentifier == Bundle.main.bundleIdentifier
    }

    private static func marker(in folder: URL) -> URL { folder.appendingPathComponent(".kerf-export") }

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
