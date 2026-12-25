import Foundation
import Testing
@testable import Kerf

struct FollowedItemTests {
    /// Another disk could be at the old place by then.
    @Test(arguments: ["", "exports"])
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
