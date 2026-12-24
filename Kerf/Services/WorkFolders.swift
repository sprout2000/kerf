import AppKit

/// The temporary folders exports write to. They are remembered while in use, so that the next launch
/// can remove those left behind by a crash: on other volumes than the startup disk, unfinished
/// videos could otherwise stay for good in a hidden folder.
struct WorkFolders {
    var defaults = UserDefaults.standard

    /// Followed by the path of the folder. The value is the process that uses it. With a key for
    /// each folder, several copies of the app don't overwrite each other's.
    private static let keyPrefix = "exportFolder "

    /// Creates a temporary folder on the volume `url` is on. The system doesn't follow a
    /// symbolic link to another volume by itself.
    func make(for url: URL) throws -> URL {
        let target = url.deletingLastPathComponent().resolvingSymlinksInPath()
        let folder = try FileManager.default.url(for: .itemReplacementDirectory, in: .userDomainMask,
                                                 appropriateFor: target.appendingPathComponent(url.lastPathComponent),
                                                 create: true)
        if Self.isTemporary(folder) {
            defaults.set(Int(getpid()), forKey: Self.keyPrefix + folder.path)
        }
        return folder
    }

    /// Removes the folder with its contents, and forgets it unless it may still be there.
    func remove(_ folder: URL) {
        try? FileManager.default.removeItem(at: folder)
        if !FileManager.default.fileExists(atPath: folder.path), Self.isVolumeMounted(of: folder) {
            defaults.removeObject(forKey: Self.keyPrefix + folder.path)
        }
    }

    /// The folders that are no longer in use. Only for the launch: later, those of this process are.
    func leftovers(isInUse: (pid_t) -> Bool = isOtherCopyRunning) -> [URL] {
        defaults.dictionaryRepresentation().compactMap { key, value in
            guard key.hasPrefix(Self.keyPrefix), let process = value as? Int, !isInUse(pid_t(process)) else { return nil }
            let folder = URL(fileURLWithPath: String(key.dropFirst(Self.keyPrefix.count)), isDirectory: true)
            return Self.isTemporary(folder) ? folder : nil
        }
    }

    /// The process may be another app by now, or even this one.
    private static func isOtherCopyRunning(_ process: pid_t) -> Bool {
        process != getpid()
            && NSRunningApplication(processIdentifier: process)?.bundleIdentifier == Bundle.main.bundleIdentifier
    }

    /// Whether it's in one of the system's folders for temporary items. Nothing else may be removed
    /// because of what the defaults say.
    private static func isTemporary(_ folder: URL) -> Bool {
        folder.standardizedFileURL.deletingLastPathComponent().lastPathComponent == "TemporaryItems"
    }

    /// Without its disk, a folder only seems to be gone.
    private static func isVolumeMounted(of folder: URL) -> Bool {
        let parts = folder.pathComponents
        guard parts.count > 2, parts[1] == "Volumes" else { return true }
        return FileManager.default.fileExists(atPath: "/Volumes/" + parts[2])
    }
}
