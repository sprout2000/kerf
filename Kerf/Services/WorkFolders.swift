import AppKit
import os

/// The temporary folders exports write to. They are remembered while in use, so that the next launch
/// can remove those left behind by a crash: on other volumes than the startup disk, unfinished
/// videos could otherwise stay for good in a hidden folder.
struct WorkFolders: Sendable {
    /// Safe to use on any thread, although the system doesn't declare it so.
    nonisolated(unsafe) var defaults = UserDefaults.standard
    /// Tells the folders of this launch from those of earlier ones. The process ID doesn't: it can be
    /// the same again.
    var launch = currentLaunch
    var now: @Sendable () -> Date = { Date() }

    private static let currentLaunch = UUID().uuidString

    /// Followed by the path of the folder. With a key for each folder, several copies of the app
    /// don't overwrite each other's.
    private static let keyPrefix = "exportFolder "

    /// So that an entry isn't replaced between checking and changing it.
    private static let lock = OSAllocatedUnfairLock()

    /// The paths of the leftovers being removed, and whether to try again after that. If their volume doesn't
    /// respond, that doesn't end.
    private static let beingRemoved = OSAllocatedUnfairLock(initialState: [String: Bool]())

    /// How long folders are remembered that aren't found on their disk: it can be a copy with the same ID.
    private static let longestMissing: TimeInterval = 30 * 24 * 60 * 60

    /// Creates a temporary folder on the volume `url` is on. The system doesn't follow a
    /// symbolic link to another volume by itself.
    func make(for url: URL) throws -> URL {
        let target = url.deletingLastPathComponent().resolvingSymlinksInPath()
        if let folder = reusableFolder(in: target) { return folder }
        var folder = try FileManager.default.url(for: .itemReplacementDirectory, in: .userDomainMask,
                                                 appropriateFor: target.appendingPathComponent(url.lastPathComponent),
                                                 create: true)
        // If the volume has no other place for it, the system makes a visible folder next to the video.
        // It stays if it can't be removed, as in a shared folder that files can only be added to.
        if folder.deletingLastPathComponent().resolvingSymlinksInPath().path == target.path,
           (try? FileManager.default.removeItem(at: folder)) != nil {
            folder = target.appendingPathComponent(".kerf-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        }
        do {
            try use(folder)
        } catch {
            // It couldn't be recognized after a crash.
            try? FileManager.default.removeItem(at: folder)
            throw error
        }
        return folder
    }

    /// `earlier` is the entry of a folder that is used again.
    private func use(_ folder: URL, insteadOf earlier: [String: Any]? = nil) throws {
        let id = UUID().uuidString
        try Data(id.utf8).write(to: Self.marker(in: folder))
        // Otherwise it could be taken for one on another disk: the address of a share can change.
        if let earlier { replace(earlier, of: folder, with: nil) }
        remember(folder, volume: Self.volume(of: folder), id: id)
    }

    /// An empty folder of an earlier export that couldn't be removed from `target`. Otherwise there would be one
    /// more with each export.
    private func reusableFolder(in target: URL) -> URL? {
        // Only finished ones, whatever other copies of the app do.
        leftovers { _ in true }.first { folder in
            // Without resolving links: other folders can be on volumes that don't respond.
            guard folder.deletingLastPathComponent().path == target.path, let entry = entry(for: folder),
                  entry["isFinished"] as? Bool == true, !mayGetFile(entry) else { return false }
            let marker = Self.marker(in: folder)
            return Self.withLock(on: entry, waits: false) {
                guard Self.isMarker(marker, of: entry),
                      (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) == [marker.lastPathComponent]
                else { return false }
                return (try? use(folder, insteadOf: entry)) != nil
            } ?? false
        }
    }

    /// Whether a session that failed or was cancelled may still create its file there.
    private func mayGetFile(_ entry: [String: Any]) -> Bool {
        entry["mayGetFile"] as? Bool == true && isOwnerRunning(entry, by: Self.isOtherCopyRunning)
    }

    /// Keeps other copies of the app, and other threads, from using or removing the folder with this entry. Nil if
    /// that isn't possible. Only those with the same defaults look for it, so the lock is on the startup disk: not
    /// all volumes can lock files, and some servers may not let a locked one be read.
    private static func withLock<Result>(on entry: [String: Any], waits: Bool, _ body: () -> Result) -> Result? {
        guard let file = id(of: entry).map(lockFile) else { return nil }
        while true {
            let descriptor = open(file.path, O_RDONLY | O_CREAT | O_CLOEXEC, 0o600)
            guard descriptor >= 0 else { return nil }
            // Also unlocks it.
            defer { close(descriptor) }
            while flock(descriptor, waits ? LOCK_EX : LOCK_EX | LOCK_NB) != 0 {
                // A signal can end the wait.
                guard errno == EINTR else { return nil }
            }
            var locked = stat(), current = stat()
            guard fstat(descriptor, &locked) == 0 else { return nil }
            // The one who had the lock before has removed the file. Another one may be there by now.
            guard stat(file.path, &current) == 0, locked.st_ino == current.st_ino else { continue }
            defer { unlink(file.path) }
            return body()
        }
    }

    static func lockFile(for id: String) -> URL {
        // Damaged defaults may have any text.
        let name = "kerf-lock-" + id.replacingOccurrences(of: "/", with: ":")
        return FileManager.default.temporaryDirectory.appendingPathComponent(name)
    }

    /// Remembers that this process uses the folder. Its marker has the `id`: the system may give a new folder
    /// the same name as an earlier one.
    func remember(_ folder: URL, volume: String?, id: String = UUID().uuidString) {
        var entry: [String: Any] = ["process": Int(getpid()), "launch": launch, "id": id]
        entry["volume"] = volume
        entry["pathOnVolume"] = folder.pathOnVolume
        entry["fileNumber"] = try? FileManager.default.attributesOfItem(atPath: folder.path)[.systemFileNumber]
        Self.lock.withLockUnchecked {
            // One on another disk that was in the same place is still found by its path there, whatever the key says.
            if let earlier = self.entry(for: folder), let earlierID = Self.id(of: earlier), earlierID != id,
               let earlierVolume = earlier["volume"] as? String, earlierVolume != volume {
                defaults.set(earlier, forKey: Self.keyPrefix + folder.path + " " + earlierID)
            }
            defaults.set(entry, forKey: Self.keyPrefix + folder.path)
        }
    }

    /// Removes the folder with its contents, and forgets it unless that failed. Then it counts as left behind,
    /// even in this launch. `location` is where the folder is now, as far as that's known.
    ///
    /// The contents are kept if the marker is of another export, as on another disk in the same place.
    /// `id` is what `id(of:)` returned when the folder was made: a newer export may use the same path by now.
    /// A session that failed or was cancelled `mayGetFile` in it later.
    func remove(_ folder: URL, at location: URL, id: String?, mayGetFile: Bool = true) {
        var entry = entry(for: folder)
        // Only the marker can tell then.
        if let id, entry.flatMap(Self.id) != id { entry = ["id": id] }
        entry?["mayGetFile"] = mayGetFile
        remove(folder, at: location, entry: entry)
    }

    /// Tells the folder from others that are made in the same place. Nil if it isn't remembered.
    func id(of folder: URL) -> String? { entry(for: folder).flatMap(Self.id) }

    /// `entry` is the one that the folder was found with.
    private func remove(_ folder: URL, at location: URL, entry: [String: Any]?) {
        var location = location
        if Self.isMissing(location), let entry {
            location = Self.location(of: folder, entry: entry) ?? location
        }
        func remove() { removeContents(of: folder, at: location, entry: entry) }
        entry.flatMap { Self.withLock(on: $0, waits: true, remove) } ?? remove()
    }

    private func removeContents(of folder: URL, at location: URL, entry: [String: Any]?) {
        let marker = Self.marker(in: location)
        // The volume may have another ID than it had; see `location`. The marker is read after the ID: if the
        // disk is disconnected in between, that's the ID of the startup disk.
        let currentVolume = Self.volume(of: location)
        let isRecognized = entry.map { Self.isMarker(marker, of: $0) } ?? false
        let volume = isRecognized ? currentVolume : entry?["volume"] as? String
        let isOwn = isRecognized || Self.isMissing(marker)
        let items = isOwn ? try? FileManager.default.contentsOfDirectory(at: location, includingPropertiesForKeys: nil)
            : nil
        var isEmpty = items != nil
        // The marker goes last: without it, the next launch wouldn't remove what is left.
        for item in items ?? [] where item.lastPathComponent != marker.lastPathComponent {
            do { try FileManager.default.removeItem(at: item) } catch { isEmpty = false }
        }
        if isEmpty { try? FileManager.default.removeItem(at: location) }
        guard var entry else { return }
        if Self.isMissing(location), Self.isVolume(volume, at: location) {
            guard isEmpty else { return forgetLater(folder, entry: entry) }
            // A copy of the disk can have it, too.
            if let other = Self.location(of: folder, entry: entry), Self.isMarker(Self.marker(in: other), of: entry) {
                return removeContents(of: folder, at: other, entry: entry)
            }
            replace(entry, of: folder, with: nil)
            return
        }
        if isEmpty, Self.isMissing(marker), let id = Self.id(of: entry) {
            // A cancelled session can still create its file late.
            try? Data(id.utf8).write(to: marker)
        }
        entry["isFinished"] = true
        entry["missingSince"] = nil
        entry["volume"] = volume
        // It may have been moved, which not every volume can tell later.
        if isRecognized, let path = location.pathOnVolume { entry["pathOnVolume"] = path }
        replace(entry, of: folder, with: entry)
    }

    /// Like `remove`, but only if `make` made the folder for this entry: nothing else may be removed because
    /// of what the defaults say. The name doesn't tell, as it can depend on the language.
    func removeLeftover(_ folder: URL) {
        // An export may have started to use the same path in the meantime.
        guard let entry = entry(for: folder), !isInUse(entry, by: Self.isOtherCopyRunning) else { return }
        func remove() {
            guard let location = Self.location(of: folder, entry: entry, includingSameName: true) else { return }
            let marker = Self.marker(in: location)
            if Self.isMarker(marker, of: entry) {
                removeContents(of: folder, at: location, entry: entry)
            } else if Self.isMissing(marker) || (try? Data(contentsOf: marker)) != nil {
                // Gone, or of another export, such as one from another Mac to a shared disk.
                if Self.isVolume(entry["volume"] as? String, at: location) { forgetLater(folder, entry: entry) }
            }
        }
        // Another copy of the app that has the lock may be about to use the folder.
        Self.withLock(on: entry, waits: true, remove) ?? remove()
    }

    /// Forgets a folder that isn't found. Not right away if it was on another disk than the startup disk: the one
    /// in its place can be a copy, or just have the same name if it has no ID.
    private func forgetLater(_ folder: URL, entry: [String: Any]) {
        let volume = entry["volume"] as? String
        let missingSince = entry["missingSince"] as? Date ?? now()
        let isOnStartupDisk = volume == nil || volume == Self.volume(of: FileManager.default.temporaryDirectory)
        if isOnStartupDisk || now().timeIntervalSince(missingSince) > Self.longestMissing {
            replace(entry, of: folder, with: nil)
        } else if entry["missingSince"] == nil {
            var new = entry
            new["missingSince"] = missingSince
            new["isFinished"] = true
            replace(entry, of: folder, with: new)
        }
    }

    /// Earlier versions used the launch.
    private static func id(of entry: [String: Any]) -> String? { (entry["id"] ?? entry["launch"]) as? String }

    private static func isMarker(_ marker: URL, of entry: [String: Any]) -> Bool {
        guard let id = id(of: entry) else { return false }
        return (try? Data(contentsOf: marker)) == Data(id.utf8)
    }

    /// Where the folder is now: its disk may have been renamed, or be mounted somewhere else. Nil if
    /// it isn't found there. It may still exist then, as a copy of a disk can have the same UUID.
    /// A share can have another address then. But another one of the same name may not respond, so exports
    /// don't look there.
    private static func location(of folder: URL, entry: [String: Any], includingSameName: Bool = false) -> URL? {
        let volume = entry["volume"] as? String
        let isInPlace = isVolume(volume, at: folder)
        let hasMarker = isMarker(marker(in: folder), of: entry)
        if isInPlace, hasMarker { return folder }
        // Even if a volume with the same UUID is in place, that can be a copy.
        if let volume {
            let volumes = mountedVolumes(identifiedBy: volume, includingSameName: includingSameName)
            func find(_ place: (MountedVolume) -> URL?) -> URL? {
                for volume in volumes {
                    // A newer export may be using the same path there.
                    if let place = place(volume), isMarker(marker(in: place), of: entry) { return place }
                }
                return nil
            }
            if let path = entry["pathOnVolume"] as? String,
               let found = find({ $0.url.appendingPathComponent(path, isDirectory: true) }) { return found }
            // It may have been moved, or a folder that it's in.
            if let number = (entry["fileNumber"] as? NSNumber)?.uint64Value,
               let found = find({ $0.item(number) }) { return found }
        }
        if isInPlace { return folder }
        // A network drive's address can change, and earlier versions stored other IDs for them. But a local
        // volume with another UUID is a copy.
        let canHaveOtherID = isOnNetwork(folder) || volume.flatMap(UUID.init) == nil
        return hasMarker && canHaveOtherID ? folder : nil
    }

    private struct MountedVolume {
        let url: URL
        /// Nil if it's on the network.
        let localID: fsid_t?

        /// Where the item with this number is now. Nil if it's gone, or if the volume can't tell, as with exFAT.
        func item(_ number: UInt64) -> URL? {
            var path = [CChar](repeating: 0, count: Int(PATH_MAX))
            guard var localID, fsgetpath(&path, path.count, &localID, number) > 0 else { return nil }
            return URL(fileURLWithPath: path.withUnsafeBytes(String.init(nullTerminated:)), isDirectory: true)
        }
    }

    private static func isOnNetwork(_ folder: URL) -> Bool {
        var volume = statfs()
        return statfs(folder.path, &volume) == 0 && volume.networkAddress != nil
    }

    /// Whether these can be addresses of the same shared folder: that of its server can change.
    static func isSameShare(_ address: String, _ other: String) -> Bool {
        func name(_ address: String) -> Substring? { address.contains("/") ? address.split(separator: "/").last : nil }
        return address == other || name(address) != nil && name(address) == name(other)
    }

    /// Those that may be the volume; the marker tells. Shares that only have the same name come last.
    /// Local volumes without a UUID can't be told apart otherwise.
    /// Unlike `FileManager`, this asks no volume on the network for its properties: it may not respond.
    private static func mountedVolumes(identifiedBy id: String, includingSameName: Bool) -> [MountedVolume] {
        var list: UnsafeMutablePointer<statfs>?
        let count = getmntinfo_r_np(&list, MNT_NOWAIT)
        defer { free(list) }
        // Neither a UUID nor the address of a share.
        let isPath = id.hasPrefix("/") && !id.hasPrefix("//")
        var sameName: [MountedVolume] = []
        let same = UnsafeBufferPointer(start: list, count: Int(max(0, count))).compactMap { volume -> MountedVolume? in
            let url = URL(fileURLWithPath: volume.mountPath, isDirectory: true)
            if let address = volume.networkAddress {
                let share = MountedVolume(url: url, localID: nil)
                if address == id { return share }
                if includingSameName, isSameShare(address, id) { sameName.append(share) }
                return nil
            }
            let uuid = (try? url.resourceValues(forKeys: [.volumeUUIDStringKey]))?.volumeUUIDString
            return uuid == id || uuid == nil && isPath ? MountedVolume(url: url, localID: volume.f_fsid) : nil
        }
        return same + sameName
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

    /// False without the folder's disk, or with another one in its place: then the folder only seems to be gone.
    private static func isVolume(_ volume: String?, at location: URL) -> Bool {
        volume == nil || volume == self.volume(of: location)
    }

    /// Changes an entry, or removes it, unless another export uses the same path by now.
    private func replace(_ entry: [String: Any], of folder: URL, with new: [String: Any]?) {
        Self.lock.withLockUnchecked {
            guard let current = self.entry(for: folder), Self.id(of: current) == Self.id(of: entry) else { return }
            defaults.set(new, forKey: Self.keyPrefix + folder.path)
        }
    }

    private func entry(for folder: URL) -> [String: Any]? {
        defaults.dictionary(forKey: Self.keyPrefix + folder.path)
    }

    private func isInUse(_ entry: [String: Any], by isOtherCopy: (pid_t) -> Bool) -> Bool {
        entry["isFinished"] as? Bool != true && isOwnerRunning(entry, by: isOtherCopy)
    }

    /// Whether the entry is of this launch, or of another copy of the app that is still running.
    private func isOwnerRunning(_ entry: [String: Any], by isOtherCopy: (pid_t) -> Bool) -> Bool {
        if entry["launch"] as? String == launch { return true }
        // Damaged defaults may have a number that can't be a process: then the cast fails.
        return (entry["process"] as? pid_t).map(isOtherCopy) ?? false
    }

    /// Removes the folders that are no longer in use, each on its own queue: its volume may not respond.
    func removeLeftovers() {
        for folder in leftovers() {
            guard Self.startRemoving(folder) else { continue }
            DispatchQueue(label: "WorkFolders", qos: .utility).async {
                repeat { removeLeftover(folder) } while Self.endRemoving(folder)
            }
        }
    }

    /// False if the folder is already being removed. Then that is tried again afterwards.
    private static func startRemoving(_ folder: URL) -> Bool {
        beingRemoved.withLock { $0.updateValue($0[folder.path] != nil, forKey: folder.path) == nil }
    }

    /// Whether to try again. Otherwise the folder no longer counts as being removed.
    private static func endRemoving(_ folder: URL) -> Bool {
        beingRemoved.withLock {
            $0[folder.path] = $0[folder.path] == true ? false : nil
            return $0[folder.path] != nil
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

    /// Identifies the volume the folder is on, or would be on if it's gone.
    static func volume(of folder: URL) -> String? {
        var url = folder
        while !FileManager.default.fileExists(atPath: url.path), url.pathComponents.count > 1 {
            url.deleteLastPathComponent()
        }
        // Another server's volume can have the same name, and so the same place.
        var volume = statfs()
        if statfs(url.path, &volume) == 0, let address = volume.networkAddress { return address }
        // URLs remember it, even if another disk is in the same place by now.
        url.removeAllCachedResourceValues()
        // Not every volume has a UUID.
        let values = try? url.resourceValues(forKeys: [.volumeUUIDStringKey, .volumeURLKey])
        return values?.volumeUUIDString ?? values?.volume?.path
    }
}
