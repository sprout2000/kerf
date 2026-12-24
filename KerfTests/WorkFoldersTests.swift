import Foundation
import Testing
@testable import Kerf

final class WorkFoldersTests {
    let suite = "WorkFoldersTests-\(UUID().uuidString)"
    let folders: WorkFolders
    let folder: URL

    init() throws {
        folders = WorkFolders(defaults: try #require(UserDefaults(suiteName: suite)))
        folder = try TestVideo.makeTemporaryFolder()
    }

    deinit {
        UserDefaults.standard.removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: folder)
    }

    private func exists(_ url: URL) -> Bool { FileManager.default.fileExists(atPath: url.path) }

    @Test func aFolderLeftBehindIsRemovedWithItsContents() throws {
        let left = try folders.make(for: folder.appendingPathComponent("a.mov"))
        let video = left.appendingPathComponent("a.mov")
        try Data([1]).write(to: video)

        // As after a restart, with other objects.
        let next = WorkFolders(defaults: try #require(UserDefaults(suiteName: suite)))
        #expect(next.leftovers().map(\.path) == [left.path])
        next.leftovers().forEach(next.removeLeftover)
        #expect(!exists(video))
        #expect(!exists(left))
        #expect(next.leftovers().isEmpty)
    }

    @Test func aFinishedExportLeavesNothingToRemove() throws {
        let used = try folders.make(for: folder.appendingPathComponent("a.mov"))
        folders.remove(used)
        #expect(!exists(used))
        #expect(folders.leftovers().isEmpty)
    }

    @Test func foldersInUseByAnotherCopyAreKept() throws {
        let used = try folders.make(for: folder.appendingPathComponent("a.mov"))
        defer { folders.remove(used) }
        var asked: [pid_t] = []
        #expect(folders.leftovers { asked.append($0); return true }.isEmpty)
        #expect(asked == [getpid()])
        #expect(exists(used))
    }

    /// The marker has to stay with it.
    @Test func aVideoThatCannotBeRemovedIsRemovedLater() throws {
        let left = try folders.make(for: folder.appendingPathComponent("a.mov"))
        let video = left.appendingPathComponent("a.mov")
        try Data([1]).write(to: video)
        try FileManager.default.setAttributes([.immutable: true], ofItemAtPath: video.path)
        folders.remove(left)
        #expect(exists(video))
        folders.leftovers().forEach(folders.removeLeftover)
        #expect(folders.leftovers().map(\.path) == [left.path])

        try FileManager.default.setAttributes([.immutable: false], ofItemAtPath: video.path)
        folders.leftovers().forEach(folders.removeLeftover)
        #expect(!exists(left))
        #expect(folders.leftovers().isEmpty)
    }

    @Test func aFolderThatCannotBeReadIsRememberedUntilItCan() throws {
        let parent = folder.appendingPathComponent("parent")
        let left = parent.appendingPathComponent("x")
        try FileManager.default.createDirectory(at: left, withIntermediateDirectories: true)
        folders.remember(left, volume: WorkFolders.volume(of: left))
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: parent.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: parent.path) }
        folders.leftovers().forEach(folders.removeLeftover)
        folders.remove(left)
        #expect(folders.leftovers().map(\.path) == [left.path])
    }

    /// Whatever the defaults say.
    @Test func otherFoldersAreNotRemoved() throws {
        let other = folder.appendingPathComponent("TemporaryItems/x")
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
        folders.remember(other, volume: WorkFolders.volume(of: other))
        folders.leftovers().forEach(folders.removeLeftover)
        #expect(exists(other))
        #expect(folders.leftovers().isEmpty)
    }

    /// Or while another disk has the same name.
    @Test func aFolderOnADiskThatIsNotConnectedIsRememberedUntilItIs() {
        let missing = folder.appendingPathComponent("TemporaryItems/x")
        folders.remember(missing, volume: "another disk")
        folders.leftovers().forEach(folders.removeLeftover)
        #expect(folders.leftovers().map(\.path) == [missing.path])
    }

    @Test func aFolderThatIsGoneIsForgotten() {
        let gone = folder.appendingPathComponent("TemporaryItems/x")
        folders.remember(gone, volume: WorkFolders.volume(of: gone))
        #expect(folders.leftovers().count == 1)
        folders.leftovers().forEach(folders.removeLeftover)
        #expect(folders.leftovers().isEmpty)
    }

    /// Runs `hdiutil`, whose disk images stand in for external disks.
    private func hdiutil(_ arguments: String...) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/hdiutil")
        process.arguments = arguments
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        try #require(process.terminationStatus == 0)
    }

    private func makeDisk(_ name: String) throws -> URL {
        let image = folder.appendingPathComponent(name + ".dmg")
        try hdiutil("create", "-size", "10m", "-fs", "HFS+", "-volname", "KerfTest", image.path)
        return image
    }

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
        defer { folders.remove(made) }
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

        folders.leftovers().forEach(folders.removeLeftover)
        #expect(folders.leftovers().map(\.path) == [left.path])

        // Another disk with the same name in the same place.
        try hdiutil("attach", other.path, "-nobrowse", "-mountpoint", volume.path)
        folders.leftovers().forEach(folders.removeLeftover)
        #expect(folders.leftovers().map(\.path) == [left.path])
        try hdiutil("detach", volume.path, "-force")

        try hdiutil("attach", disk.path, "-nobrowse", "-mountpoint", volume.path)
        #expect(exists(left))
        folders.leftovers().forEach(folders.removeLeftover)
        #expect(!exists(left))
        #expect(folders.leftovers().isEmpty)
    }
}
