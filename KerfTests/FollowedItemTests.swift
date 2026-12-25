import Foundation
import Testing
@testable import Kerf

struct FollowedItemTests {
    /// Another disk could be at the old place by then.
    /// The last name starts with a character that is combined with the slash before it.
    @Test(arguments: ["", "exports", "\u{301}exports"])
    func aDisconnectedDiskStaysWhereItWasLast(folder: String) async throws {
        let disk = try await BlockingIO.runToEnd { try RenamableDisk() }
        defer { disk.remove() }
        func place(on disk: URL) -> URL {
            folder.isEmpty ? disk : disk.appendingPathComponent(folder, isDirectory: true)
        }
        let old = place(on: disk.old), new = place(on: disk.new)
        try FileManager.default.createDirectory(at: old, withIntermediateDirectories: true)
        let item = FollowedItem(old)
        #expect(item.url.path == old.path)
        try await BlockingIO.runToEnd { disk.rename() }
        #expect(item.url.path == new.path)
        // Not with force: following it must not keep the disk from being ejected.
        try await BlockingIO.runToEnd { try hdiutil("detach", disk.new.path) }
        #expect(item.url.path == new.path)
    }

    /// The folder itself stays where it is.
    @Test func aLinkToTheStartupDiskIsFollowedAfterItsDiskIsRenamed() async throws {
        let target = try TestVideo.makeTemporaryFolder()
        defer { try? FileManager.default.removeItem(at: target) }
        let disk = try await BlockingIO.runToEnd { try RenamableDisk() }
        defer { disk.remove() }
        let link = disk.old.appendingPathComponent("exports")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)
        let item = FollowedItem(link)
        #expect(item.url == link)
        try await BlockingIO.runToEnd { disk.rename() }
        #expect(item.url.resolvingSymlinksInPath().path == target.resolvingSymlinksInPath().path)
    }

    @Test func aMovedFolderIsNotFollowed() throws {
        let parent = try TestVideo.makeTemporaryFolder()
        defer { try? FileManager.default.removeItem(at: parent) }
        let folder = parent.appendingPathComponent("a", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        let item = FollowedItem(folder)
        try FileManager.default.moveItem(at: folder, to: parent.appendingPathComponent("b"))
        #expect(item.url == folder)
    }
}
