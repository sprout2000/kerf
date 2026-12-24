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

    private func remember(_ url: URL) {
        folders.defaults.set(1, forKey: "exportFolder " + url.path)
    }

    @Test func aFolderLeftBehindIsRemovedWithItsContents() throws {
        let left = try folders.make(for: folder.appendingPathComponent("a.mov"))
        let video = left.appendingPathComponent("a.mov")
        try Data([1]).write(to: video)

        // As after a restart, with other objects.
        let next = WorkFolders(defaults: try #require(UserDefaults(suiteName: suite)))
        #expect(next.leftovers().map(\.path) == [left.path])
        next.leftovers().forEach(next.remove)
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

    /// Whatever the defaults say.
    @Test func onlyTemporaryFoldersAreRemoved() throws {
        remember(folder)
        remember(folder.appendingPathComponent("TemporaryItems"))
        remember(folder.appendingPathComponent("TemporaryItems/x/.."))
        remember(URL(fileURLWithPath: "/"))
        #expect(folders.leftovers().isEmpty)
    }

    @Test func aFolderOnADiskThatIsNotConnectedIsRememberedUntilItIs() {
        let missing = URL(fileURLWithPath: "/Volumes/\(UUID().uuidString)/.TemporaryItems/folders.501/TemporaryItems/x")
        remember(missing)
        folders.leftovers().forEach(folders.remove)
        #expect(folders.leftovers().map(\.path) == [missing.path])
    }

    @Test func aFolderThatIsGoneIsForgotten() {
        remember(folder.appendingPathComponent("TemporaryItems/x"))
        #expect(folders.leftovers().count == 1)
        folders.leftovers().forEach(folders.remove)
        #expect(folders.leftovers().isEmpty)
    }
}
