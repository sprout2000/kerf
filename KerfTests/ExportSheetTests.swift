import AVFoundation
import SwiftUI
import Testing
@testable import Kerf

@MainActor
struct ExportSheetTests {
    /// All texts of the options for these modes.
    private func texts(of model: EditorModel, mode: ExportMode = .separate, cutMode: CutMode) throws -> String {
        let suite = "kerf-test-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }
        defaults.set(mode.rawValue, forKey: "exportMode")
        defaults.set(cutMode.rawValue, forKey: "exportCutMode")
        let (window, view) = makeWindow(showing: ExportSheet().environmentObject(model).defaultAppStorage(defaults),
                                        width: 520, height: 700)
        window.orderFront(nil)
        defer { window.close() }
        view.layoutSubtreeIfNeeded()
        return accessibilityTexts(in: view).joined(separator: "\n")
    }

    private let promise = String(localized: "Each segment starts at the nearest keyframe before the cut start. Plays everywhere, but may begin slightly earlier than marked.")
    private let noPromise = String(localized: "Each segment starts at the nearest keyframe before the cut start, so it may begin slightly earlier than marked.")
    private let unknown = String(localized: "Without the keyframes, it isn't known whether QuickTime Player can show the exported video properly.")
    private let warning = String(localized: "QuickTime Player and other apps that rely on macOS may show hardly any picture from the exported video, because of how the original was encoded. Some other players can play it.")

    @Test func theOptionsOnlyPromiseWhatIsKnown() async throws {
        let folder = try TestVideo.makeTemporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let model = EditorModel()
        try #require(await model.load(TestVideo.makeWithOpenKeyframes(in: folder)))
        try await wait(for: "keyframes") { !model.isScanningKeyframes }
        var texts = try texts(of: model, cutMode: .keyframe)
        #expect(texts.contains(promise), "\(texts)")
        #expect(!texts.contains(unknown) && !texts.contains(warning))

        model.segments = [Segment(start: 0.5, end: 1, colorIndex: 0)]
        texts = try self.texts(of: model, cutMode: .keyframe)
        #expect(texts.contains(noPromise) && texts.contains(warning), "\(texts)")
        #expect(!texts.contains(promise) && !texts.contains(unknown))
    }

    /// Keyframes are half a second apart.
    @Test func theOptionsSayHowMuchPlaysBeforeTheMarkedStart() async throws {
        let video = try await TestVideo.make(seconds: 2)
        defer { try? FileManager.default.removeItem(at: video) }
        let model = EditorModel()
        try #require(await model.load(video))
        try await wait(for: "keyframes") { !model.isScanningKeyframes }
        func note(_ seconds: Double) -> String {
            String(localized: "Extra video before a marked start: up to \(TimeFormat.spoken(seconds)). A precise cut hides it.")
        }
        // Whole frames from a keyframe, and the longest isn't the first.
        model.segments = [Segment(start: 0.6, end: 0.8, colorIndex: 0), Segment(start: 1.4, end: 2, colorIndex: 1)]
        #expect(isApproximately(model.longestLeadIn(mode: .separate), 0.4, tolerance: 0.001))
        #expect(isApproximately(model.longestLeadIn(mode: .merge), 0.1, tolerance: 0.001))
        var texts = try texts(of: model, cutMode: .keyframe)
        #expect(texts.contains(note(0.4)), "\(texts)")
        #expect(try !self.texts(of: model, cutMode: .precise).contains(note(0.4)))
        // Later segments of a merge have a text of their own.
        texts = try self.texts(of: model, mode: .merge, cutMode: .keyframe)
        let first = String(localized: "Extra video before the first segment: \(TimeFormat.spoken(0.1)). A precise cut hides it.")
        let between = String(localized: "A keyframe cut can't leave out everything between the segments: \(TimeFormat.spoken(0.4)) in total will still play. A precise cut hides it.")
        #expect(texts.contains(first) && texts.contains(between), "\(texts)")
        #expect(!texts.contains(note(0.1)))

        model.segments = [Segment(start: 0.5, end: 1, colorIndex: 0)]
        #expect(model.longestLeadIn(mode: .separate) < TimeFormat.shortestSpoken)
        texts = try self.texts(of: model, cutMode: .keyframe)
        #expect(!texts.contains(note(0)), "\(texts)")
    }

    @Test func theOptionsSayIfSoundIsLeftOut() async throws {
        let folder = try TestVideo.makeTemporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let model = EditorModel()
        let note = String(localized: "Some of this video's sound will be left out, because macOS can't read it.")
        try #require(await model.load(TestVideo.makeWithUnreadableSound(in: folder)))
        #expect(try texts(of: model, cutMode: .keyframe).contains(note))
        try #require(await model.load(folder.appendingPathComponent("with-sound.mov")))
        #expect(try !texts(of: model, cutMode: .keyframe).contains(note))
    }

    /// A slash in the Finder is a colon on disk.
    @Test func theFolderIsNamedAsInTheFinder() async throws {
        let folder = try TestVideo.makeTemporaryFolder()
        let video = try await TestVideo.make(seconds: 1)
        defer { [folder, video].forEach { try? FileManager.default.removeItem(at: $0) } }
        let model = EditorModel()
        try #require(await model.load(video))
        model.chosenExportFolder = folder.appendingPathComponent("10:12", isDirectory: true)
        let texts = try texts(of: model, cutMode: .keyframe)
        #expect(texts.contains("/10/12/") && !texts.contains("10:12"), "\(texts)")
    }

    /// Only H.264 videos may have such keyframes.
    @Test(arguments: [(AVVideoCodecType.h264, true), (.hevc, false)])
    func theOptionsSayIfTheKeyframesAreNotKnown(codec: AVVideoCodecType, isUnknown: Bool) async throws {
        let video = try await TestVideo.make(seconds: 1, codec: codec)
        defer { try? FileManager.default.removeItem(at: video) }
        let model = EditorModel()
        model.scanForKeyframes = { _, _ in throw CocoaError(.fileReadCorruptFile) }
        try #require(await model.load(video))
        for state in ["scanning", "failed"] {
            if state == "failed" { try await wait(for: "the scan") { model.areKeyframesUnavailable } }
            for cutMode in [CutMode.keyframe, .precise] {
                let texts = try texts(of: model, cutMode: cutMode)
                #expect(texts.contains(unknown) == isUnknown, "\(state), \(cutMode): \(texts)")
                // They are cut precisely then, which not all players support.
                #expect(!texts.contains(promise))
            }
        }
    }
}
