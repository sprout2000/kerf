import AVFoundation
import Testing
@testable import Kerf

struct LostReferencesTests {
    /// The keyframes are at 0 and 2 s.
    @Test(arguments: [false, true])
    func exportsWithoutNeededFramesAreNotSaved(isMerge: Bool) async throws {
        let folder = try TestVideo.makeTemporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let asset = AVURLAsset(url: try TestVideo.makeAV1(in: folder))
        try #require(try await asset.load(.isPlayable), "This Mac can't play AV1")
        let output = folder.appendingPathComponent("cut.mp4")
        func export(from start: Double) async throws {
            if isMerge {
                try await Exporter.exportMerged(asset: asset, ranges: [range(0, 0.5), range(start, start + 1)],
                                                to: output, fileType: .mp4) { _ in }
            } else {
                try await Exporter.export(asset: asset, timeRange: range(start, start + 1), to: output,
                                          fileType: .mp4) { _ in }
            }
        }
        for start in [1, 1.05, 3] {
            do {
                try await export(from: start)
                Issue.record("Saved from \(start) s")
            } catch ExportError.startsBetweenKeyframes {}
            #expect(!FileManager.default.fileExists(atPath: output.path))
        }
        try await export(from: 2)
        #expect(FileManager.default.fileExists(atPath: output.path))
    }

    @Test func completeExportsAreSaved() async throws {
        let folder = try TestVideo.makeTemporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let asset = AVURLAsset(url: try TestVideo.makeAV1(saysWhichFramesAreNeeded: false, in: folder))
        try #require(try await asset.load(.isPlayable), "This Mac can't play AV1")
        for start in [1, 1.05, 2, 3] {
            let output = folder.appendingPathComponent("cut-\(start).mp4")
            try await Exporter.export(asset: asset, timeRange: range(start, start + 1), to: output,
                                      fileType: .mp4) { _ in }
        }
        try await Exporter.exportMerged(asset: asset, ranges: [range(0.5, 1), range(1.5, 2.5), range(3, 4)],
                                        to: folder.appendingPathComponent("merged.mp4"), fileType: .mp4) { _ in }
    }
}
