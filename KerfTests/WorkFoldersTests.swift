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

    /// As in a shared folder that files can only be added to.
    @Test func aFolderThatCannotBeReplacedIsUsed() throws {
        let volume = folder.appendingPathComponent("volume")
        try hdiutil("attach", makeDisk("disk").path, "-nobrowse", "-owners", "on", "-mountpoint", volume.path)
        defer { try? hdiutil("detach", volume.path, "-force") }
        let place = volume.appendingPathComponent(".TemporaryItems")
        try? FileManager.default.removeItem(at: place)
        try Data().write(to: place)
        let exports = volume.appendingPathComponent("Exports")
        try FileManager.default.createDirectory(at: exports, withIntermediateDirectories: false)
        try run("/bin/chmod", ["+a", "everyone deny delete_child", exports.path])
        try run("/bin/chmod", ["+a", "everyone deny delete,directory_inherit,only_inherit", exports.path])

        let made = try folders.make(for: exports.appendingPathComponent("a.mov"))
        #expect(exists(made.appendingPathComponent(".kerf-export")))
        #expect(try FileManager.default.contentsOfDirectory(atPath: exports.path) == [made.lastPathComponent])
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
}
