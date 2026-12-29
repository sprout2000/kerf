import Foundation
import os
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

    /// Such as a drop box.
    @Test func aFolderThatCannotBeReadIsFollowed() async throws {
        let disk = try await BlockingIO.runToEnd { try RenamableDisk() }
        defer { disk.remove() }
        let old = disk.old.appendingPathComponent("drop", isDirectory: true)
        try FileManager.default.createDirectory(at: old, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o333])
        let item = FollowedItem(old)
        try await BlockingIO.runToEnd { disk.rename() }
        #expect(item.url.path == disk.new.appendingPathComponent("drop").path)
        try await BlockingIO.runToEnd { try hdiutil("detach", disk.new.path) }
    }

    /// For a moment, the disk is at neither place.
    @Test func anItemIsFoundWhileItsDiskIsBeingRenamed() async throws {
        let disk = try await BlockingIO.runToEnd { try RenamableDisk() }
        defer { disk.remove() }
        let folder = disk.old.appendingPathComponent("exports", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        let item = FollowedItem(folder)
        let isDone = OSAllocatedUnfairLock(initialState: false)
        async let failures = BlockingIO.runToEnd {
            var failures = 0
            while !isDone.withLock({ $0 }) {
                do {
                    try item.whereItIs { _ = try FileManager.default.attributesOfItem(atPath: $0.path) }
                } catch {
                    failures += 1
                }
            }
            return failures
        }
        try await BlockingIO.runToEnd {
            defer { isDone.withLock { $0 = true } }
            for _ in 0..<4 {
                disk.rename()
                try run("/usr/sbin/diskutil", ["rename", disk.new.path, disk.old.lastPathComponent])
            }
        }
        #expect(try await failures == 0)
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
