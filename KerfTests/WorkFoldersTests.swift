import AppKit
import Testing
@testable import Kerf

final class WorkFoldersTests {
    let suite = "WorkFoldersTests-\(UUID().uuidString)"
    let folders: WorkFolders
    /// As after a restart.
    let next: WorkFolders
    let folder: URL

    init() throws {
        folders = WorkFolders(defaults: try #require(UserDefaults(suiteName: suite)))
        next = WorkFolders(defaults: try #require(UserDefaults(suiteName: suite)), launch: "next")
        folder = try TestVideo.makeTemporaryFolder()
    }

    deinit {
        UserDefaults.standard.removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: folder)
    }

    private func removeLeftovers() { next.leftovers().forEach(next.removeLeftover) }

    private func exists(_ url: URL) -> Bool { FileManager.default.fileExists(atPath: url.path) }

    @Test func aFolderLeftBehindIsRemovedWithItsContents() throws {
        let left = try folders.make(for: folder.appendingPathComponent("a.mov"))
        let video = left.appendingPathComponent("a.mov")
        try Data([1]).write(to: video)

        #expect(next.leftovers().map(\.path) == [left.path])
        removeLeftovers()
        #expect(!exists(video))
        #expect(!exists(left))
        #expect(next.leftovers().isEmpty)
    }

    @Test func aFinishedExportLeavesNothingToRemove() throws {
        let used = try folders.make(for: folder.appendingPathComponent("a.mov"))
        folders.remove(used, at: used, id: nil)
        #expect(!exists(used))
        #expect(next.leftovers().isEmpty)
    }

    @Test func foldersInUseByAnotherCopyAreKept() throws {
        let used = try folders.make(for: folder.appendingPathComponent("a.mov"))
        defer { folders.remove(used, at: used, id: nil) }
        var asked: [pid_t] = []
        #expect(next.leftovers { asked.append($0); return true }.isEmpty)
        #expect(asked == [getpid()])
        #expect(exists(used))
    }

    /// They are looked for again whenever a disk is connected.
    @Test func foldersOfThisLaunchAreKept() throws {
        let used = try folders.make(for: folder.appendingPathComponent("a.mov"))
        defer { folders.remove(used, at: used, id: nil) }
        #expect(folders.leftovers { _ in false }.isEmpty)
        folders.removeLeftover(used)
        #expect(exists(used))
        #expect(next.leftovers().map(\.path) == [used.path])
    }

    @Test func aNumberThatCannotBeAProcessIsNotInUse() {
        next.defaults.set(["process": 99_999_999_999], forKey: "exportFolder /x")
        #expect(next.leftovers { _ in true }.map(\.path) == ["/x"])
    }

    @MainActor @Test func leftoversAreRemovedWhenADiskIsConnected() async throws {
        let left = try folders.make(for: folder.appendingPathComponent("a.mov"))
        let delegate = AppDelegate()
        delegate.workFolders = next
        let center = NotificationCenter()
        delegate.removeLeftoversOnMount(notifiedBy: center)
        #expect(exists(left))
        center.post(name: NSWorkspace.didMountNotification, object: nil)
        try await wait(for: "the leftover to be removed") { next.leftovers().isEmpty }
        #expect(!exists(left))
    }

    /// The marker has to stay with it.
    @Test func aVideoThatCannotBeRemovedIsRemovedLater() throws {
        let left = try folders.make(for: folder.appendingPathComponent("a.mov"))
        let video = left.appendingPathComponent("a.mov")
        try Data([1]).write(to: video)
        try FileManager.default.setAttributes([.immutable: true], ofItemAtPath: video.path)
        folders.remove(left, at: left, id: nil)
        #expect(exists(video))
        removeLeftovers()
        #expect(next.leftovers().map(\.path) == [left.path])

        try FileManager.default.setAttributes([.immutable: false], ofItemAtPath: video.path)
        removeLeftovers()
        #expect(!exists(left))
        #expect(next.leftovers().isEmpty)
    }

    @Test func aFolderThatCannotBeReadIsRememberedUntilItCan() throws {
        let parent = folder.appendingPathComponent("parent")
        let left = parent.appendingPathComponent("x")
        try FileManager.default.createDirectory(at: left, withIntermediateDirectories: true)
        folders.remember(left, volume: WorkFolders.volume(of: left))
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: parent.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: parent.path) }
        removeLeftovers()
        folders.remove(left, at: left, id: nil)
        #expect(next.leftovers().map(\.path) == [left.path])
    }

    /// Whatever the defaults say.
    @Test func otherFoldersAreNotRemoved() throws {
        let other = folder.appendingPathComponent("TemporaryItems/x")
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
        folders.remember(other, volume: WorkFolders.volume(of: other))
        removeLeftovers()
        #expect(exists(other))
        #expect(next.leftovers().isEmpty)
    }

    /// Or while another disk has the same name.
    @Test func aFolderOnADiskThatIsNotConnectedIsRememberedUntilItIs() {
        let missing = folder.appendingPathComponent("TemporaryItems/x")
        folders.remember(missing, volume: "another disk")
        removeLeftovers()
        #expect(next.leftovers().map(\.path) == [missing.path])
    }

    @Test func aFolderThatIsGoneIsForgotten() {
        let gone = folder.appendingPathComponent("TemporaryItems/x")
        folders.remember(gone, volume: WorkFolders.volume(of: gone))
        #expect(next.leftovers().count == 1)
        removeLeftovers()
        #expect(next.leftovers().isEmpty)
    }

    private func makeFolder(_ url: URL, id: String) throws {
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        try Data(id.utf8).write(to: url.appendingPathComponent(".kerf-export"))
        folders.remember(url, volume: WorkFolders.volume(of: url), id: id)
    }

    private func makeDisk(_ name: String) throws -> URL { try KerfTests.makeDisk(name, in: folder) }

    /// Otherwise the finished file would be copied across volumes, without a way to cancel.
    @Test func theFolderIsOnTheVolumeBehindASymbolicLink() throws {
        let volume = folder.appendingPathComponent("volume")
        try hdiutil("attach", makeDisk("disk").path, "-nobrowse", "-mountpoint", volume.path)
        defer { try? hdiutil("detach", volume.path, "-force") }
        let link = folder.appendingPathComponent("link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: volume)

        func device(_ url: URL) throws -> Int? {
            try FileManager.default.attributesOfItem(atPath: url.path)[.systemNumber] as? Int
        }
        let made = try folders.make(for: link.appendingPathComponent("a.mov"))
        defer { folders.remove(made, at: made, id: nil) }
        #expect(try device(made) == device(volume))
        #expect(try device(made) != device(folder))
    }

    @Test func aFolderIsRemovedOnceItsOwnDiskIsBack() throws {
        let volume = folder.appendingPathComponent("volume")
        let (disk, other) = (try makeDisk("disk"), try makeDisk("other"))
        defer { try? hdiutil("detach", volume.path, "-force") }
        try hdiutil("attach", disk.path, "-nobrowse", "-mountpoint", volume.path)
        let left = try folders.make(for: volume.appendingPathComponent("a.mov"))
        try Data([1]).write(to: left.appendingPathComponent("a.mov"))
        try hdiutil("detach", volume.path, "-force")

        removeLeftovers()
        #expect(next.leftovers().map(\.path) == [left.path])

        // Another disk with the same name in the same place.
        try hdiutil("attach", other.path, "-nobrowse", "-mountpoint", volume.path)
        removeLeftovers()
        #expect(next.leftovers().map(\.path) == [left.path])
        try hdiutil("detach", volume.path, "-force")

        try hdiutil("attach", disk.path, "-nobrowse", "-mountpoint", volume.path)
        #expect(exists(left))
        removeLeftovers()
        #expect(!exists(left))
        #expect(next.leftovers().isEmpty)
    }

    /// As when the disk was renamed, or another one with its name was connected first.
    @Test(arguments: [false, true])
    func aFolderIsFoundWhereItsDiskIsNow(isPlaceTaken: Bool) throws {
        let (volume, moved) = (folder.appendingPathComponent("volume"), folder.appendingPathComponent("moved"))
        let disk = try makeDisk("disk")
        defer { for url in [volume, moved] where exists(url) { try? hdiutil("detach", url.path, "-force") } }
        try hdiutil("attach", disk.path, "-nobrowse", "-mountpoint", volume.path)
        let left = try folders.make(for: volume.appendingPathComponent("a.mov"))
        try Data([1]).write(to: left.appendingPathComponent("a.mov"))
        let root = try #require(try left.resourceValues(forKeys: [.volumeURLKey]).volume).path
        let path = String(left.path.dropFirst(root.count + 1))
        try hdiutil("detach", volume.path, "-force")

        if isPlaceTaken {
            try hdiutil("attach", makeDisk("other").path, "-nobrowse", "-mountpoint", volume.path)
        }
        try hdiutil("attach", disk.path, "-nobrowse", "-mountpoint", moved.path)
        #expect(exists(moved.appendingPathComponent(path)))
        removeLeftovers()
        #expect(!exists(moved.appendingPathComponent(path)))
        #expect(next.leftovers().isEmpty)
    }

    /// A copy made before the export has the same UUID, but not the folder.
    @Test func aCopyOfTheDiskIsNotMistakenForIt() throws {
        let (volume, moved) = (folder.appendingPathComponent("volume"), folder.appendingPathComponent("moved"))
        let (copyVolume, copy) = (folder.appendingPathComponent("copy"), folder.appendingPathComponent("copy.dmg"))
        let disk = try makeDisk("disk")
        try FileManager.default.copyItem(at: disk, to: copy)
        defer {
            for url in [volume, moved, copyVolume] where exists(url) { try? hdiutil("detach", url.path, "-force") }
        }
        try hdiutil("attach", disk.path, "-nobrowse", "-mountpoint", volume.path)
        let left = try folders.make(for: volume.appendingPathComponent("a.mov"))
        let id = WorkFolders.volume(of: left)
        try hdiutil("detach", volume.path, "-force")

        try hdiutil("attach", copy.path, "-nobrowse", "-mountpoint", copyVolume.path)
        #expect(WorkFolders.volume(of: copyVolume) == id)
        removeLeftovers()
        #expect(next.leftovers().map(\.path) == [left.path])

        try hdiutil("attach", disk.path, "-nobrowse", "-mountpoint", moved.path)
        removeLeftovers()
        #expect(next.leftovers().isEmpty)
    }

    /// It has the same UUID there, but the folder is on the disk that is mounted somewhere else.
    @Test func aCopyInTheOldPlaceOfTheDiskIsNotMistakenForIt() throws {
        let (volume, moved) = (folder.appendingPathComponent("volume"), folder.appendingPathComponent("moved"))
        let (disk, copy) = (try makeDisk("disk"), folder.appendingPathComponent("copy.dmg"))
        try FileManager.default.copyItem(at: disk, to: copy)
        defer { for url in [volume, moved] where exists(url) { try? hdiutil("detach", url.path, "-force") } }
        try hdiutil("attach", disk.path, "-nobrowse", "-mountpoint", volume.path)
        let left = try folders.make(for: volume.appendingPathComponent("a.mov"))
        let root = try #require(try left.resourceValues(forKeys: [.volumeURLKey]).volume).path
        let path = String(left.path.dropFirst(root.count + 1))
        try hdiutil("detach", volume.path, "-force")

        try hdiutil("attach", disk.path, "-nobrowse", "-mountpoint", moved.path)
        try hdiutil("attach", copy.path, "-nobrowse", "-mountpoint", volume.path)
        try #require(exists(moved.appendingPathComponent(path)))
        removeLeftovers()
        #expect(!exists(moved.appendingPathComponent(path)))
        #expect(next.leftovers().isEmpty)
    }

    /// The system then makes a visible folder next to the video.
    @Test func theFolderIsHiddenEvenIfTheDiskHasNoPlaceForIt() throws {
        let (volume, moved) = (folder.appendingPathComponent("volume"), folder.appendingPathComponent("moved"))
        let disk = try makeDisk("disk")
        defer { for url in [volume, moved] where exists(url) { try? hdiutil("detach", url.path, "-force") } }
        try hdiutil("attach", disk.path, "-nobrowse", "-mountpoint", volume.path)
        let place = volume.appendingPathComponent(".TemporaryItems")
        try? FileManager.default.removeItem(at: place)
        try Data().write(to: place)
        let exports = volume.appendingPathComponent("Exports")
        try FileManager.default.createDirectory(at: exports, withIntermediateDirectories: false)

        let left = try folders.make(for: exports.appendingPathComponent("a.mov"))
        #expect(exists(left))
        let shown = try FileManager.default.contentsOfDirectory(at: exports, includingPropertiesForKeys: nil,
                                                                options: .skipsHiddenFiles)
        #expect(shown.isEmpty, "\(shown)")
        let name = left.lastPathComponent
        try hdiutil("detach", volume.path, "-force")

        // It's still found if the disk is somewhere else after a crash.
        try hdiutil("attach", disk.path, "-nobrowse", "-mountpoint", moved.path)
        let movedFolder = moved.appendingPathComponent("Exports").appendingPathComponent(name)
        try #require(exists(movedFolder))
        removeLeftovers()
        #expect(!exists(movedFolder))
        #expect(next.leftovers().isEmpty)
    }

    /// As when its disk was disconnected during the export, and is connected again.
    @Test func aFolderThatCouldNotBeRemovedIsRemovedInTheSameLaunch() throws {
        let left = try folders.make(for: folder.appendingPathComponent("a.mov"))
        let video = left.appendingPathComponent("a.mov")
        try Data([1]).write(to: video)
        try FileManager.default.setAttributes([.immutable: true], ofItemAtPath: video.path)
        #expect(folders.leftovers().isEmpty)
        folders.remove(left, at: left, id: nil)
        #expect(folders.leftovers().map(\.path) == [left.path])

        try FileManager.default.setAttributes([.immutable: false], ofItemAtPath: video.path)
        folders.leftovers().forEach(folders.removeLeftover)
        #expect(!exists(left))
        #expect(folders.leftovers().isEmpty)
    }

    @Test func aFileThatCannotBeRemovedDoesNotKeepTheOthers() throws {
        let left = try folders.make(for: folder.appendingPathComponent("a.mov"))
        let files = (0..<8).map { left.appendingPathComponent("\($0).mov") }
        for file in files { try Data([1]).write(to: file) }
        try FileManager.default.setAttributes([.immutable: true], ofItemAtPath: files[3].path)
        defer {
            try? FileManager.default.setAttributes([.immutable: false], ofItemAtPath: files[3].path)
            try? FileManager.default.removeItem(at: left)
        }
        folders.remove(left, at: left, id: nil)
        #expect(files.filter(exists) == [files[3]])
        #expect(exists(left.appendingPathComponent(".kerf-export")))
    }

    /// An earlier version stored another ID for network drives, and the address can change too.
    @Test func aFolderIsRecognizedEvenIfItsDiskHasAnotherID() throws {
        let left = try folders.make(for: folder.appendingPathComponent("a.mov"))
        let key = "exportFolder " + left.path
        var entry = try #require(folders.defaults.dictionary(forKey: key))
        entry["volume"] = "/Volumes/share"
        folders.defaults.set(entry, forKey: key)
        removeLeftovers()
        #expect(!exists(left))
        #expect(next.leftovers().isEmpty)
    }

    /// A copy made after the crash has the folder too. The one on the first disk still has to be removed.
    @Test func aCopyWithAnotherIDInTheOldPlaceIsNotMistakenForTheDisk() throws {
        let volume = folder.appendingPathComponent("volume")
        let (disk, other) = (try makeDisk("disk"), try makeDisk("other"))
        defer { try? hdiutil("detach", volume.path, "-force") }
        try hdiutil("attach", disk.path, "-nobrowse", "-mountpoint", volume.path)
        let left = try folders.make(for: volume.appendingPathComponent("a.mov"))
        let marker = left.appendingPathComponent(".kerf-export")
        let content = try Data(contentsOf: marker)
        try hdiutil("detach", volume.path, "-force")

        try hdiutil("attach", other.path, "-nobrowse", "-mountpoint", volume.path)
        try FileManager.default.createDirectory(at: left, withIntermediateDirectories: true)
        try content.write(to: marker)
        removeLeftovers()
        #expect(exists(left))
        #expect(next.leftovers().map(\.path) == [left.path])
        try hdiutil("detach", volume.path, "-force")

        try hdiutil("attach", disk.path, "-nobrowse", "-mountpoint", volume.path)
        removeLeftovers()
        #expect(!exists(left))
        #expect(next.leftovers().isEmpty)
    }

    private func makeDiskWithoutID() throws -> URL {
        let disk = folder.appendingPathComponent("disk.img")
        try run("/usr/sbin/mkfile", ["-n", "20m", disk.path])
        try run("/sbin/newfs_msdos", ["-I", "0", "-s", "40960", "-S", "512", "-h", "16", "-u", "63", disk.path])
        return disk
    }

    private func attachDiskWithoutID(_ disk: URL, at place: URL) throws {
        try hdiutil("attach", "-imagekey", "diskimage-class=CRawDiskImage", disk.path, "-nobrowse",
                    "-mountpoint", place.path)
    }

    @Test(arguments: [nil, "//me@server/Videos"])
    func aCopyOnADiskWithoutAnIDIsNotMistakenForTheFolder(share: String?) throws {
        let (volume, other) = (folder.appendingPathComponent("volume"), folder.appendingPathComponent("other"))
        defer { for url in [volume, other] where exists(url) { try? hdiutil("detach", url.path, "-force") } }
        try hdiutil("attach", makeDisk("disk").path, "-nobrowse", "-mountpoint", volume.path)
        let left = try folders.make(for: volume.appendingPathComponent("a.mov"))
        let path = try #require(left.pathOnVolume)
        if let share { folders.remember(left, volume: share, id: try #require(folders.id(of: left))) }
        try attachDiskWithoutID(makeDiskWithoutID(), at: other)
        let copy = other.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: copy.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: left, to: copy)
        try hdiutil("detach", volume.path, "-force")
        removeLeftovers()
        #expect(exists(copy))
        #expect(folders.id(of: left) != nil)
    }

    /// As some FAT disks. Then only the marker tells whether it's the same disk.
    @Test func aFolderIsFoundWhereADiskWithoutAnIDIsNow() throws {
        let disk = try makeDiskWithoutID()
        let (volume, moved) = (folder.appendingPathComponent("volume"), folder.appendingPathComponent("moved"))
        defer { for url in [volume, moved] where exists(url) { try? hdiutil("detach", url.path, "-force") } }
        try attachDiskWithoutID(disk, at: volume)
        try #require(volume.diskUUID == nil)
        let left = try folders.make(for: volume.appendingPathComponent("a.mov"))
        let path = try #require(left.pathOnVolume)
        try hdiutil("detach", volume.path, "-force")
        try attachDiskWithoutID(disk, at: moved)
        #expect(exists(moved.appendingPathComponent(path)))
        removeLeftovers()
        #expect(!exists(moved.appendingPathComponent(path)))
        #expect(folders.id(of: left) == nil)
    }

    /// As in a shared folder that files can only be added to.
    @Test func aFolderThatCannotBeReplacedIsUsed() throws {
        let volume = folder.appendingPathComponent("volume")
        defer { try? hdiutil("detach", volume.path, "-force") }
        let exports = try attachDiskWithoutRemoval(at: volume, in: folder)

        let made = try folders.make(for: exports.appendingPathComponent("a.mov"))
        #expect(exists(made.appendingPathComponent(".kerf-export")))
        #expect(try FileManager.default.contentsOfDirectory(atPath: exports.path) == [made.lastPathComponent])

        // It stays, but there aren't more with each export.
        let video = made.appendingPathComponent("a.mov")
        try Data([1]).write(to: video)
        #expect(try folders.make(for: exports.appendingPathComponent("b.mov")) != made)
        folders.remove(made, at: made, id: nil)
        #expect(!exists(video))
        let id = folders.id(of: made)
        // The address of a share can change. That doesn't make it another folder.
        let key = "exportFolder " + made.path
        var entry = try #require(folders.defaults.dictionary(forKey: key))
        entry["volume"] = "//me@server/Videos"
        folders.defaults.set(entry, forKey: key)
        #expect(try next.make(for: exports.appendingPathComponent("c.mov")) == made)
        #expect(folders.defaults.dictionaryRepresentation().keys.filter { $0.hasPrefix(key) } == [key])
        #expect(folders.id(of: made) != id)
        #expect(!next.leftovers { _ in true }.map(\.path).contains(made.path))

        // In the same launch, a cancelled session may still create its file.
        next.remove(made, at: made, id: nil)
        let other = try next.make(for: exports.appendingPathComponent("d.mov"))
        #expect(other != made)
        next.remove(other, at: other, id: nil, mayGetFile: false)
        #expect(try next.make(for: exports.appendingPathComponent("e.mov")) == other)
        #expect(try FileManager.default.contentsOfDirectory(atPath: exports.path).count == 3)
    }

    /// As with the folder of the videos, which has the work folder if the disk has no other place for it.
    @Test(arguments: [false, true])
    func aFolderIsFoundIfItWasMoved(isOnOtherDisk: Bool) throws {
        let volume = folder.appendingPathComponent("volume")
        if isOnOtherDisk {
            try hdiutil("attach", makeDisk("disk").path, "-nobrowse", "-mountpoint", volume.path)
        } else {
            try FileManager.default.createDirectory(at: volume, withIntermediateDirectories: false)
        }
        defer { if isOnOtherDisk { try? hdiutil("detach", volume.path, "-force") } }
        let exports = volume.appendingPathComponent("Exports"), renamed = volume.appendingPathComponent("Renamed")
        let left = exports.appendingPathComponent(".kerf-1")
        try makeFolder(left, id: "1")
        try Data([1]).write(to: left.appendingPathComponent("a.mov"))
        try FileManager.default.moveItem(at: exports, to: renamed)

        removeLeftovers()
        #expect(try FileManager.default.contentsOfDirectory(atPath: renamed.path).isEmpty)
        #expect(next.leftovers().isEmpty)
    }

    /// The disk in the old place can be a copy with the same ID, while the first one isn't connected.
    @Test func aFolderMissingOnAnotherDiskIsRememberedForAWhile() throws {
        let volume = folder.appendingPathComponent("volume")
        let (disk, copy) = (try makeDisk("disk"), folder.appendingPathComponent("copy.dmg"))
        try FileManager.default.copyItem(at: disk, to: copy)
        defer { try? hdiutil("detach", volume.path, "-force") }
        try hdiutil("attach", disk.path, "-nobrowse", "-mountpoint", volume.path)
        let left = try folders.make(for: volume.appendingPathComponent("a.mov"))
        try hdiutil("detach", volume.path, "-force")

        try hdiutil("attach", copy.path, "-nobrowse", "-mountpoint", volume.path)
        try #require(!exists(left))
        removeLeftovers()
        #expect(next.leftovers().map(\.path) == [left.path])
        var later = next
        later.now = { Date(timeIntervalSinceNow: 20 * 24 * 60 * 60) }
        later.removeLeftover(left)
        #expect(next.leftovers().map(\.path) == [left.path])
        try hdiutil("detach", volume.path, "-force")

        try hdiutil("attach", disk.path, "-nobrowse", "-mountpoint", volume.path)
        try #require(exists(left))
        removeLeftovers()
        #expect(!exists(left))
        #expect(next.leftovers().isEmpty)

        folders.remember(left, volume: WorkFolders.volume(of: volume))
        removeLeftovers()
        #expect(next.leftovers().map(\.path) == [left.path])
        later.now = { Date(timeIntervalSinceNow: 40 * 24 * 60 * 60) }
        later.removeLeftover(left)
        #expect(next.leftovers().isEmpty)
    }

    /// The server's address can change, as in another network.
    @Test func sharesAreRecognizedByTheirName() {
        let share = "//me@server._smb._tcp.local/Videos"
        #expect(WorkFolders.isSameShare("//me@192.168.1.2/Videos", share))
        #expect(!WorkFolders.isSameShare("//me@192.168.1.2/Music", share))
        #expect(!WorkFolders.isSameShare("6214C961-6467-495E-A4E6-7310AB3C2B79", share))
        #expect(WorkFolders.isSameShare("server:/Videos", "other:/Videos"))
    }

    /// As when another copy of the app is about to use it.
    @Test func aLockedFolderIsRemovedOnceItIsUnlocked() async throws {
        let left = try folders.make(for: folder.appendingPathComponent("a.mov"))
        let marker = left.appendingPathComponent(".kerf-export")
        let lockFile = try WorkFolders.lockFile(for: #require(folders.id(of: left)))
        let descriptor = open(lockFile.path, O_RDONLY | O_CREAT, 0o600)
        try #require(flock(descriptor, LOCK_EX) == 0)
        next.removeLeftovers()
        try await Task.sleep(nanoseconds: 200_000_000)
        #expect(exists(left))
        // It's used by that one now, which made a new marker.
        try FileManager.default.removeItem(at: marker)
        try Data("newer".utf8).write(to: marker)
        folders.remember(left, volume: WorkFolders.volume(of: left), id: "newer")
        close(descriptor)
        try await Task.sleep(nanoseconds: 200_000_000)
        #expect(exists(marker))
        #expect(folders.id(of: left) == "newer")
        #expect(!exists(lockFile))
        folders.remove(left, at: left, id: "newer")
        #expect(!exists(left))
    }

    /// Several disks can be connected at the same time.
    @MainActor @Test func removingLeftoversSeveralTimesAtOnceWorks() async throws {
        let left = try (0..<4).map { try folders.make(for: folder.appendingPathComponent("\($0).mov")) }
        for _ in 0..<20 { next.removeLeftovers() }
        try await wait(for: "the leftovers to be removed") { next.leftovers().isEmpty }
        #expect(!left.contains(where: exists))
    }

    /// As on a shared disk, which another Mac exports to.
    @Test func aFolderOfAnotherExportInTheSamePlaceIsKept() throws {
        let left = try folders.make(for: folder.appendingPathComponent("a.mov"))
        defer { try? FileManager.default.removeItem(at: left) }
        try Data("another".utf8).write(to: left.appendingPathComponent(".kerf-export"))
        removeLeftovers()
        #expect(exists(left))
        #expect(next.leftovers().isEmpty)
    }

    /// As when the disk was replaced by another one during the export.
    @Test func finishingAnExportKeepsAnotherOneInTheSamePlace() throws {
        let used = try folders.make(for: folder.appendingPathComponent("a.mov"))
        defer { try? FileManager.default.removeItem(at: used) }
        let marker = used.appendingPathComponent(".kerf-export"), video = used.appendingPathComponent("a.mov")
        let own = try Data(contentsOf: marker)
        try Data("another".utf8).write(to: marker)
        try Data([1]).write(to: video)
        folders.remove(used, at: used, id: nil)
        #expect(exists(video))
        // Its own may still be on the other disk.
        #expect(next.leftovers().map(\.path) == [used.path])

        try own.write(to: marker)
        removeLeftovers()
        #expect(!exists(used))
        #expect(next.leftovers().isEmpty)
    }

    /// Also if the newer one has replaced what is remembered.
    @Test func finishingAnExportKeepsANewerOneInTheSamePlace() throws {
        let used = try folders.make(for: folder.appendingPathComponent("a.mov"))
        defer { try? FileManager.default.removeItem(at: used) }
        let id = try #require(folders.id(of: used))
        let video = used.appendingPathComponent("a.mov")
        try Data([1]).write(to: video)
        folders.remember(used, volume: WorkFolders.volume(of: used), id: "newer")
        try Data("newer".utf8).write(to: used.appendingPathComponent(".kerf-export"))
        folders.remove(used, at: used, id: id)
        #expect(exists(video))
        #expect(folders.id(of: used) == "newer")
        #expect(folders.leftovers().isEmpty)

        folders.remove(used, at: used, id: "newer")
        #expect(!exists(used))
        #expect(folders.id(of: used) == nil)
    }

    /// The system may give a new folder the same name as an earlier one.
    @Test func aNewerFolderInTheSamePlaceOnARenamedDiskIsKept() throws {
        let (volume, moved) = (folder.appendingPathComponent("volume"), folder.appendingPathComponent("moved"))
        let disk = try makeDisk("disk")
        defer { for url in [volume, moved] where exists(url) { try? hdiutil("detach", url.path, "-force") } }
        try hdiutil("attach", disk.path, "-nobrowse", "-mountpoint", volume.path)
        let left = try folders.make(for: volume.appendingPathComponent("a.mov"))
        let root = try #require(try left.resourceValues(forKeys: [.volumeURLKey]).volume).path
        let marker = left.appendingPathComponent(".kerf-export")
        #expect(exists(marker))
        try Data("newer".utf8).write(to: marker)
        try hdiutil("detach", volume.path, "-force")

        try hdiutil("attach", disk.path, "-nobrowse", "-mountpoint", moved.path)
        removeLeftovers()
        #expect(exists(moved.appendingPathComponent(String(left.path.dropFirst(root.count + 1)))))
    }

    /// Shares without a place for temporary folders always get the same name.
    @Test func aFolderOnAnotherDiskInTheSamePlaceIsNotForgotten() throws {
        let (volume, moved) = (folder.appendingPathComponent("volume"), folder.appendingPathComponent("moved"))
        let (disk, other) = (try makeDisk("disk"), try makeDisk("other"))
        defer { for url in [volume, moved] where exists(url) { try? hdiutil("detach", url.path, "-force") } }
        let left = volume.appendingPathComponent("same")
        try hdiutil("attach", disk.path, "-nobrowse", "-mountpoint", volume.path)
        try makeFolder(left, id: "1")
        try hdiutil("detach", volume.path, "-force")
        try hdiutil("attach", other.path, "-nobrowse", "-mountpoint", volume.path)
        try makeFolder(left, id: "2")
        #expect(folders.id(of: left) == "2")
        folders.remove(left, at: left, id: "2")
        #expect(!exists(left))

        // Whether it's back in the same place or not.
        try hdiutil("attach", disk.path, "-nobrowse", "-mountpoint", moved.path)
        try #require(exists(moved.appendingPathComponent("same")))
        removeLeftovers()
        #expect(!exists(moved.appendingPathComponent("same")))
        #expect(next.leftovers().isEmpty)
    }

    /// The one who has the lock writes the marker first.
    @Test func aFolderThatIsAboutToBeUsedIsNotForgotten() async throws {
        let left = try folders.make(for: folder.appendingPathComponent("a.mov"))
        defer { try? FileManager.default.removeItem(at: left) }
        let id = try #require(folders.id(of: left))
        let descriptor = open(WorkFolders.lockFile(for: id).path, O_RDONLY | O_CREAT, 0o600)
        try #require(flock(descriptor, LOCK_EX) == 0)
        try Data("newer".utf8).write(to: left.appendingPathComponent(".kerf-export"))
        next.removeLeftovers()
        try await Task.sleep(nanoseconds: 200_000_000)
        #expect(folders.id(of: left) == id)
        folders.remember(left, volume: WorkFolders.volume(of: left), id: "newer")
        close(descriptor)
        try await Task.sleep(nanoseconds: 200_000_000)
        #expect(folders.id(of: left) == "newer")
    }

    /// Shares can't tell where a folder is by its number.
    @Test func aFolderThatWasMovedDuringTheExportIsFoundByItsNewPath() throws {
        let volume = folder.appendingPathComponent("volume")
        try hdiutil("attach", makeDisk("disk").path, "-nobrowse", "-mountpoint", volume.path)
        defer { try? hdiutil("detach", volume.path, "-force") }
        let exports = volume.appendingPathComponent("Exports"), renamed = volume.appendingPathComponent("Renamed")
        let left = exports.appendingPathComponent(".kerf-1"), moved = renamed.appendingPathComponent(".kerf-1")
        try makeFolder(left, id: "1")
        try Data([1]).write(to: left.appendingPathComponent("a.mov"))
        let key = "exportFolder " + left.path
        var entry = try #require(folders.defaults.dictionary(forKey: key))
        entry["fileNumber"] = nil
        folders.defaults.set(entry, forKey: key)
        try FileManager.default.moveItem(at: exports, to: renamed)

        let video = moved.appendingPathComponent("a.mov")
        try FileManager.default.setAttributes([.immutable: true], ofItemAtPath: video.path)
        folders.remove(left, at: moved, id: "1")
        try FileManager.default.setAttributes([.immutable: false], ofItemAtPath: video.path)
        #expect(exists(video))
        removeLeftovers()
        #expect(!exists(moved))
        #expect(next.leftovers().isEmpty)
    }

    /// A copy made after the crash has the same UUID and the folder, too.
    @Test func aFolderIsAlsoRemovedFromACopyOfTheDisk() throws {
        let (volume, moved) = (folder.appendingPathComponent("volume"), folder.appendingPathComponent("moved"))
        let (disk, copy) = (try makeDisk("disk"), folder.appendingPathComponent("copy.dmg"))
        defer { for url in [volume, moved] where exists(url) { try? hdiutil("detach", url.path, "-force") } }
        try hdiutil("attach", disk.path, "-nobrowse", "-mountpoint", volume.path)
        let left = try folders.make(for: volume.appendingPathComponent("a.mov"))
        let path = try #require(left.pathOnVolume)
        try hdiutil("detach", volume.path, "-force")
        try FileManager.default.copyItem(at: disk, to: copy)

        try hdiutil("attach", copy.path, "-nobrowse", "-mountpoint", volume.path)
        try hdiutil("attach", disk.path, "-nobrowse", "-mountpoint", moved.path)
        let both = [volume, moved].map { $0.appendingPathComponent(path) }
        try #require(both.allSatisfy(exists))
        // It isn't forgotten if only one of them can be removed.
        let video = both[1].appendingPathComponent("a.mov")
        try Data([1]).write(to: video)
        try FileManager.default.setAttributes([.immutable: true], ofItemAtPath: video.path)
        removeLeftovers()
        #expect(exists(video))
        #expect(next.leftovers().map(\.path) == [left.path])
        try FileManager.default.setAttributes([.immutable: false], ofItemAtPath: video.path)
        removeLeftovers()
        #expect(!both.contains(where: exists))
        #expect(next.leftovers().isEmpty)
    }
}
