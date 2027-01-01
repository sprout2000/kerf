import AppKit
import AVFoundation
import Carbon.HIToolbox
import Combine
import Foundation
import IOKit.pwr_mgt
import os
import Testing
import UniformTypeIdentifiers
import VideoToolbox
@testable import Kerf

@MainActor
final class EditorModelTests {
    let source: URL
    let model = EditorModel()
    private var beepCount = 0

    init() async throws {
        source = try await TestVideo.make(seconds: 2, keyframeInterval: 15)
        model.beep = { [unowned self] in self.beepCount += 1 }
        model.confirmDiscardingSegments = { _ in true }
        await model.load(source)
    }

    deinit {
        try? FileManager.default.removeItem(at: source)
    }

    private var frame: Double { 1.0 / model.frameRate }

    private func waitForPlayer() async throws {
        try await wait(for: "player") { model.player.currentItem?.status == .readyToPlay }
    }

    /// Blocks the main thread, so the player runs on without its time being reported.
    /// Returns the player's time.
    private func playUnreported() -> Double {
        Thread.sleep(forTimeInterval: 0.1)
        return model.player.currentTime().seconds
    }

    private func waitForKeyframes() async throws {
        try await wait(for: "keyframe scan") { !model.isScanningKeyframes }
    }

    private func keyEvent(_ characters: String, keyCode: UInt16, modifiers: NSEvent.ModifierFlags = [],
                          isARepeat: Bool = false, ignoringModifiers: String? = nil,
                          in window: NSWindow? = nil) -> NSEvent? {
        NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: modifiers,
                         timestamp: 0, windowNumber: window?.windowNumber ?? 0, context: nil,
                         characters: characters, charactersIgnoringModifiers: ignoringModifiers ?? characters,
                         isARepeat: isARepeat, keyCode: keyCode)
    }

    // MARK: Timecode

    /// Compares what the export sheet says with what the exported file has.
    @Test(arguments: [ExportMode.separate, .merge], [ContainerFormat.source, .mov, .mp4])
    func theTimecodeNoteMatchesTheExport(mode: ExportMode, container: ContainerFormat) async throws {
        let rich = try await TestVideo.make(seconds: 2, withTimecode: true)
        defer { try? FileManager.default.removeItem(at: rich) }

        // The second segment follows on from the first, leaves a gap, or overlaps it.
        for secondStart in [1, 1.5, 0.5] {
            await model.load(rich)
            // Of the last export: nothing can be edited behind it.
            model.exportResult = nil
            model.seek(to: 1)
            model.splitSelectedSegment()
            try #require(model.segments.count == 2)
            model.moveEdge(of: model.segments[1].id, start: secondStart)

            let loss = model.timecodeLoss(mode: mode, container: container, cutMode: .precise)
            if mode == .merge, secondStart != 1 {
                #expect(loss == .gapsOrOverlaps)
            } else {
                #expect(loss == (container == .mp4 ? .format : nil))
            }

            let folder = try TestVideo.makeTemporaryFolder()
            defer { try? FileManager.default.removeItem(at: folder) }
            model.exportResult = nil
            startExport(of: model, to: folder, mode: mode, container: container)
            try await wait(for: "export") { !model.isExporting }
            let files = try #require(model.exportResult).files
            try #require(files.count == (mode == .merge ? 1 : 2))
            for url in files {
                let timecodes = try await AVURLAsset(url: url).loadTracks(withMediaType: .timecode)
                #expect(timecodes.isEmpty == (loss != nil))
            }
        }
    }

    /// Compares what the export sheet says with what the exported file has, for a video named
    /// `video.<pathExtension>`.
    @Test(arguments: ["mov", "m4v", "mp4"], [ContainerFormat.source, .mov, .mp4])
    func theChapterNoteMatchesTheExport(pathExtension: String, container: ContainerFormat) async throws {
        let folder = try TestVideo.makeTemporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let video = folder.appendingPathComponent("video.\(pathExtension)")
        try FileManager.default.moveItem(at: try await TestVideo.make(seconds: 1, withChapters: true), to: video)
        await model.load(video)

        for mode in [ExportMode.separate, .merge] {
            model.exportResult = nil
            startExport(of: model, to: folder, mode: mode, container: container)
            try await wait(for: "export") { !model.isExporting }
            let file = try #require(model.exportResult?.files.first)
            let hasChapters = try await !AVURLAsset(url: file).load(.availableChapterLocales).isEmpty
            #expect(hasChapters != model.losesChapters(container: container))
        }
    }

    @Test func videosWithoutChaptersHaveNoChapterNote() {
        #expect(!model.losesChapters(container: .mp4))
    }

    @Test func videosWithoutTimecodeHaveNoTimecodeNote() {
        #expect(model.timecodeLoss(mode: .merge, container: .mp4, cutMode: .precise) == nil)
    }

    // MARK: Loading

    @Test func loadingCreatesOneSegmentCoveringTheWholeVideo() {
        #expect(model.errorMessage == nil)
        #expect(model.hasVideo)
        #expect(isApproximately(model.duration, 2, tolerance: 0.05))
        #expect(isApproximately(model.frameRate, 30, tolerance: 0.5))
        #expect(model.segments.count == 1)
        #expect(model.segments[0].start == 0)
        #expect(model.segments[0].end == model.duration)
        #expect(model.selectedSegmentID == model.segments[0].id)
    }

    @Test func loadingAnInvalidFileReportsAnError() async throws {
        let damaged = try TestVideo.makeDamaged()
        defer { try? FileManager.default.removeItem(at: damaged) }

        let fresh = EditorModel()
        fresh.beep = {}
        await fresh.load(damaged)
        #expect(fresh.errorMessage != nil)
        #expect(!fresh.hasVideo)
    }

    /// In a damaged file, the duration can be anything. Times that don't fit into an integer crash.
    @Test func aVideoWithAnImpossibleDurationIsRefused() async throws {
        let seconds: Int64 = 1 << 53
        try await TestVideo.claimDuration(seconds, of: source)
        #expect(try await TestVideo.duration(of: source) == Double(seconds))

        let fresh = EditorModel()
        #expect(await !fresh.load(source))
        #expect(fresh.errorMessage == EditorError.unsupported(source.lastPathComponent).localizedDescription)
        #expect(!fresh.hasVideo)
    }

    @Test func theLongestDurationCanBeUsed() async throws {
        let longest = EditorModel.longestDuration
        try await TestVideo.claimDuration(Int64(longest), of: source)

        let fresh = EditorModel()
        #expect(await fresh.load(source))
        fresh.seek(to: fresh.duration)
        fresh.splitSelectedSegment()
        #expect(fresh.currentTime == longest)
        // The track's timescale can be anything, too.
        #expect(Int64(exactly: longest * Double(CMTimeScale.max)) != nil)
    }

    /// The messages name them as supported.
    @Test func transportStreamsCanBeOpened() async throws {
        let folder = try TestVideo.makeTemporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let stream = try await TestVideo.makeTransportStream(from: source, in: folder)

        #expect(await model.load(stream))
        #expect(model.duration > 1)
    }

    /// The system's own message for these is only "Cannot Open".
    @Test(arguments: ["mkv", "mp4", "ts"])
    func filesInOtherFormatsNameTheSupportedOnes(pathExtension: String) async throws {
        let folder = try TestVideo.makeTemporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("other.\(pathExtension)")
        try Data([0x1A, 0x45, 0xDF, 0xA3] + [UInt8](repeating: 7, count: 2000)).write(to: file)

        await model.load(file)
        #expect(model.errorMessage == EditorError.unsupported("other.\(pathExtension)").localizedDescription)
        #expect(model.url == source)
    }

    /// Such as after a failed recording or copy.
    @Test(arguments: ["ts", "mov", "mp4"], [0, 1880, 4_000_000, 6_000_000])
    func filesWithoutContentSaySo(pathExtension: String, size: Int) async throws {
        let folder = try TestVideo.makeTemporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("blank.\(pathExtension)")
        try Data(count: size).write(to: file)

        #expect(await !model.load(file))
        // Only parts of the largest one are read.
        let name = "blank.\(pathExtension)"
        let error = size > 5_000_000 ? EditorError.probablyNoContent(name) : .noContent(name)
        #expect(model.errorMessage == error.localizedDescription)
        #expect(model.loadingURL == nil)
        #expect(model.url == source)
    }

    @Test(arguments: [100_000, 6_000_000])
    func filesThatOnlyStartWithZerosHaveContent(zeros: Int) async throws {
        let folder = try TestVideo.makeTemporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("late.ts")
        try (Data(count: zeros) + Data([7])).write(to: file)

        #expect(await !model.load(file))
        #expect(model.errorMessage == EditorError.unsupported("late.ts").localizedDescription)
    }

    /// The error must not wait for the disk.
    @Test func aDiskThatStopsRespondingDoesNotHoldUpTheError() async throws {
        let damaged = try TestVideo.makeDamaged()
        defer { try? FileManager.default.removeItem(at: damaged) }
        let volume = StuckVolume()
        defer { volume.release() }
        model.checkLimit = .milliseconds(100)
        model.checkContent = { _, _ in volume.block(); return .none }

        #expect(await !model.load(damaged))
        #expect(volume.wasAsked && !volume.hasAnswered)
        #expect(model.errorMessage == EditorError.unsupported(damaged.lastPathComponent).localizedDescription)
        #expect(model.loadingURL == nil)
    }

    /// Looking again could ask to connect to its server a second time.
    @Test func aLostOriginalIsOnlyLookedForOnce() async throws {
        let count = OSAllocatedUnfairLock(initialState: 0)
        model.findOriginal = { _ in
            count.withLock { $0 += 1 }
            throw CocoaError(.fileNoSuchFile)
        }
        #expect(await !model.load(source))
        #expect(count.withLock { $0 } == 1)
        #expect(model.errorMessage != nil)
    }

    /// The name shown is the alias's, but its original is checked.
    @Test func anAliasOfAFileWithoutContentSaysSo() async throws {
        let folder = try TestVideo.makeTemporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("blank.ts")
        try Data(count: 1880).write(to: file)
        let alias = folder.appendingPathComponent("blank alias")
        try URL.writeBookmarkData(file.bookmarkData(options: .suitableForBookmarkFile), to: alias)

        #expect(await !model.load(alias))
        #expect(model.errorMessage == EditorError.noContent("blank alias").localizedDescription)
    }

    @Test func missingFilesAreNotCalledUnsupported() async throws {
        await model.load(URL(fileURLWithPath: "/nonexistent/missing.mp4"))
        #expect(model.errorMessage != nil)
        #expect(model.errorMessage != EditorError.unsupported("missing.mp4").localizedDescription)
    }

    @Test(arguments: [(CMTime(value: 1001, timescale: 24000), 23.976), (CMTime(value: 1001, timescale: 30000), 29.97),
                      (CMTime(value: 1, timescale: 25), 25)] as [(CMTime, Double)])
    func theSummaryShowsFractionalFrameRates(frameDuration: CMTime, fps: Double) async throws {
        let url = try await TestVideo.make(seconds: 1, frameDuration: frameDuration)
        defer { try? FileManager.default.removeItem(at: url) }
        await model.load(url)
        #expect(model.mediaSummary.hasSuffix(" \(fps.formatted()) fps"), "\(model.mediaSummary)")
    }

    @Test func theSummaryShowsEachTracksOwnFrameRate() async throws {
        let slow = try await TestVideo.make(seconds: 2, frameDuration: CMTime(value: 1, timescale: 10))
        let folder = try TestVideo.makeTemporaryFolder()
        defer {
            try? FileManager.default.removeItem(at: slow)
            try? FileManager.default.removeItem(at: folder)
        }
        let output = folder.appendingPathComponent("two-tracks.mov")
        try await TestVideo.combine([(slow, .video), (source, .video)], to: output) { _, track in
            track.isEnabled = true
        }
        await model.load(output)
        let parts = model.mediaSummary.components(separatedBy: " · ")
        try #require(parts.count == 2)
        #expect(parts[0].hasSuffix(" 10 fps"), "\(parts[0])")
        #expect(parts[1].hasSuffix(" 30 fps"), "\(parts[1])")
    }

    @Test func onlyTheFirstOfSeveralVideosIsOpened() async throws {
        let other = try await TestVideo.make(seconds: 1)
        defer { try? FileManager.default.removeItem(at: other) }
        #expect(model.open([other]))
        #expect(model.errorMessage == nil)
        try await wait(for: "other video") { model.url == other }

        #expect(model.open([source, other]))
        try await wait(for: "first video") { model.url == source }
        try await wait(for: "message") { model.errorMessage != nil }

        #expect(!model.open([]))
    }

    @Test func theVideoAmongOtherFilesIsOpened() async throws {
        let folder = try TestVideo.makeTemporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let video = folder.appendingPathComponent("video.mov")
        try FileManager.default.copyItem(at: source, to: video)
        let subtitles = folder.appendingPathComponent("video.srt")
        let picture = folder.appendingPathComponent("video.jpg")
        for file in [subtitles, picture] { try Data("other".utf8).write(to: file) }

        #expect(model.open([subtitles, video, picture]))
        try await wait(for: "video") { model.url == video }
        // Long enough for a message: there was no other video to ignore.
        try await Task.sleep(for: .milliseconds(100))
        #expect(model.errorMessage == nil)

        #expect(model.open([subtitles, picture]))
        try await wait(for: "message") { model.errorMessage != nil }
        #expect(model.errorMessage?.contains(subtitles.lastPathComponent) == true)
        #expect(model.url == video)
    }

    /// The system can play them, but doesn't know their names.
    @Test(arguments: ["clip.m2t", "CLIP.MOD"])
    func camcorderVideosAreRecognizedByName(name: String) async throws {
        let folder = try TestVideo.makeTemporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let clip = folder.appendingPathComponent(name)
        let stream = try await TestVideo.makeTransportStream(from: source, in: folder)
        try FileManager.default.moveItem(at: stream, to: clip)
        #expect(model.open([folder.appendingPathComponent("notes.txt"), clip]))
        try await wait(for: "the video") { model.url == clip }
        #expect(model.errorMessage == nil)
        #expect(model.open([clip, source]))
        try await wait(for: "the message") { model.errorMessage != nil }
        // Music and other files can end in `.mod`, too.
        #expect(model.url == (name == "clip.m2t" ? clip : source))
    }

    @Test(arguments: ["other.mkv", "other.webm", "other.wmv", "other.mov alias", "other.movのエイリアス", "other"])
    func ignoredFilesThatMayBeVideosAreMentioned(name: String) async throws {
        #expect(model.open([source.deletingLastPathComponent().appendingPathComponent(name), source]))
        try await wait(for: "message") { model.errorMessage != nil }
        #expect(model.errorMessage == String(localized: "Only one video can be open at a time. The others were ignored."))
        #expect(model.url == source)
    }

    @Test(arguments: ["LICENSE", "video.srt"])
    func theErrorNamesTheVideoThatCannotBePlayed(otherName: String) async throws {
        let folder = try TestVideo.makeTemporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let files = [otherName, "video.webm"].map(folder.appendingPathComponent)
        for file in files { try Data("other".utf8).write(to: file) }

        #expect(model.open(files))
        try await wait(for: "message") { model.errorMessage != nil }
        #expect(model.errorMessage?.contains("video.webm") == true)
    }

    /// Without the name of a video among the files, one that may be a video is tried.
    @Test(arguments: ["holiday.mov alias", "holiday.movのエイリアス", "holiday.mov的替身"])
    func anAliasAmongOtherFilesIsOpened(name: String) async throws {
        let folder = try TestVideo.makeTemporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let notes = folder.appendingPathComponent("notes.txt")
        try Data("other".utf8).write(to: notes)
        let alias = folder.appendingPathComponent(name)
        try URL.writeBookmarkData(source.bookmarkData(options: .suitableForBookmarkFile), to: alias)
        let editingSession = model.editingSession

        #expect(model.open([notes, alias]))
        try await wait(for: "the video") { model.loadingURL == nil && model.editingSession != editingSession }
        #expect(model.errorMessage == nil)
    }

    @Test(arguments: ["Notes", "Clips.mov"])
    func foldersBesideAVideoDoNotMatter(name: String) async throws {
        let folder = URL(fileURLWithPath: "/\(name)", isDirectory: true)
        let editingSession = model.editingSession
        #expect(model.open([folder, source]))
        try await wait(for: "the video") { model.loadingURL == nil && model.editingSession != editingSession }
        #expect(model.url == source)
        // The message would come right after the video.
        try await Task.sleep(for: .milliseconds(200))
        #expect(model.errorMessage == nil)
    }

    @Test func aliasesOpenTheirOriginal() async throws {
        let folder = try TestVideo.makeTemporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let alias = folder.appendingPathComponent("video.mov alias")
        try URL.writeBookmarkData(source.bookmarkData(options: .suitableForBookmarkFile), to: alias)
        #expect(await model.load(alias))
        #expect(model.url?.resolvingSymlinksInPath() == source.resolvingSymlinksInPath())

        // Overwritten with a video, it keeps its alias mark.
        let file = try FileHandle(forWritingTo: alias)
        try file.truncate(atOffset: 0)
        try file.write(contentsOf: Data(contentsOf: source))
        try file.close()
        let video = folder.appendingPathComponent("overwritten.mov")
        try FileManager.default.moveItem(at: alias, to: video)
        #expect(try URL(fileURLWithPath: video.path).resourceValues(forKeys: [.isAliasFileKey]).isAliasFile == true)
        #expect(await model.load(video))
        #expect(model.url == video)

        // Links stay where they are, so exports go next to them.
        let link = folder.appendingPathComponent("link.mov")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: source)
        #expect(await model.load(link))
        #expect(model.url == link)
    }

    @Test func openingAnotherVideoAsksBeforeDiscardingSegments() async throws {
        let other = try await TestVideo.make(seconds: 1)
        defer { try? FileManager.default.removeItem(at: other) }
        var asked: [URL] = []
        var answer = false
        model.confirmDiscardingSegments = { [unowned model] in
            asked.append($0)
            // Behind the question, nothing may change.
            #expect(!model.canOpen)
            #expect(!model.canEdit)
            return answer
        }
        model.seek(to: 1)
        model.splitSelectedSegment()
        let segments = model.segments

        #expect(await !model.load(other))
        #expect(asked == [other])
        #expect(model.url == source)
        #expect(model.segments == segments)
        #expect(model.canEdit)

        answer = true
        #expect(await model.load(other))
        #expect(asked == [other, other])
        #expect(model.url == other)
        #expect(model.segments.count == 1)
        #expect(model.canEdit)
    }

    @Test func nothingIsAskedWithoutSegmentsToLose() async throws {
        model.confirmDiscardingSegments = { _ in Issue.record("Asked without segments to lose"); return false }
        // Unchanged since the video was opened.
        #expect(await model.load(source))

        model.deleteSelectedSegment()
        #expect(await model.load(source))
    }

    /// The one that hangs must not replace the other once its disk responds again.
    @Test func anotherVideoCanBeOpenedWhileADiskDoesNotRespond() async throws {
        let other = try await TestVideo.make(seconds: 1)
        defer { try? FileManager.default.removeItem(at: other) }
        let volume = StuckVolume()
        defer { volume.release() }
        model.findOriginal = { [source] url in
            if url == source { volume.block() }
            return url
        }
        let hanging = Task { await model.load(source) }
        try await wait(for: "disk") { volume.wasAsked }
        #expect(model.loadingURL == source)

        #expect(await model.load(other))
        #expect(!volume.hasAnswered)

        volume.release()
        #expect(await !hanging.value)
        #expect(model.url == other)
        #expect(model.loadingURL == nil)
        #expect(model.errorMessage == nil)
    }

    @Test func aFileThatCannotBeOpenedAsksNothing() async throws {
        let damaged = try TestVideo.makeDamaged()
        defer { try? FileManager.default.removeItem(at: damaged) }
        model.confirmDiscardingSegments = { _ in Issue.record("Asked for a damaged file"); return true }
        model.seek(to: 1)
        model.splitSelectedSegment()

        #expect(await !model.load(damaged))
        #expect(model.segments.count == 2)
    }

    @Test func onlySegmentsThatWereNotExportedAreAskedAbout() async throws {
        let folder = try TestVideo.makeTemporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        var asked = 0
        model.confirmDiscardingSegments = { _ in asked += 1; return false }

        // Cancelled after the first of two segments.
        try await exportTwoSegments(to: folder) { [model] in model.cancelExport() }
        #expect(await !model.load(source))
        #expect(asked == 1)

        // Without the second one. Nothing can be edited behind the message about the last export.
        model.exportResult = nil
        let (first, second) = (model.segments[0].id, model.segments[1].id)
        model.setEnabled(false, for: second)
        startExport(of: model, to: folder)
        try await wait(for: "export") { !model.isExporting }
        #expect(await !model.load(source))
        #expect(asked == 2)

        // Now only the second one, but the first is saved already.
        model.exportResult = nil
        model.setEnabled(true, for: second)
        model.setEnabled(false, for: first)
        startExport(of: model, to: folder)
        try await wait(for: "export") { !model.isExporting }

        // Changed since it was exported.
        model.exportResult = nil
        let end = model.segments[1].end
        model.selectSegment(second, seek: false)
        model.seek(to: 1.5)
        model.setEnd()
        #expect(await !model.load(source))
        #expect(asked == 3)

        // Back to what was exported.
        model.seek(to: end)
        model.setEnd()
        #expect(await model.load(source))
        #expect(asked == 3)
    }

    @Test func aFailedFirstVideoIsTheOnlyThingReported() async throws {
        let damaged = try TestVideo.makeDamaged()
        defer { try? FileManager.default.removeItem(at: damaged) }
        #expect(model.open([damaged, source]))
        try await wait(for: "message") { model.errorMessage != nil }
        // Long enough for a second message.
        try await Task.sleep(for: .milliseconds(100))
        #expect(model.errorMessage?.contains(damaged.lastPathComponent) == true)
        model.dismissError()
        #expect(model.errorMessage == nil)
    }

    /// Views that don't show the time would be updated 30 times a second.
    @Test func playingOnlyUpdatesThePlayhead() async throws {
        try await waitForPlayer()
        model.togglePlay()
        try await wait(for: "playback") { model.isPlaying && model.currentTime >= 0.1 }
        var updates = 0
        let observation = model.objectWillChange.sink { updates += 1 }
        defer { observation.cancel() }
        let start = model.currentTime
        try await wait(for: "more playback") { model.currentTime >= start + 0.5 }
        #expect(updates == 0)
    }

    @Test func theMenusUpdateOnlyWhenWhatTheyShowChanges() async throws {
        let menus = MenuState(model: model)
        var updates = 0
        let observation = menus.objectWillChange.sink { updates += 1 }
        defer { observation.cancel() }
        #expect(menus.values.canEdit && menus.values.canExport && menus.values.isSelectedSegmentEnabled)

        // As dragging an edge does.
        model.segments[0].end -= 0.5
        // Long enough for an update.
        try await Task.sleep(for: .milliseconds(100))
        #expect(updates == 0)

        model.toggleSelectedSegment()
        try await wait(for: "excluded segment") { !menus.values.isSelectedSegmentEnabled }
        #expect(!menus.values.canExport)
        #expect(menus.values.canEdit)
        #expect(updates == 1)
    }

    /// Keys don't either. The message may name segments by their numbers.
    @Test func theMenusDoNotEditBehindAMessage() async throws {
        let menus = MenuState(model: model)
        model.exportResult = .finished([source])
        try await wait(for: "disabled menus") { !menus.values.canEdit }
        model.exportResult = nil
        try await wait(for: "enabled menus") { menus.values.canEdit }

        #expect(await !model.load(URL(fileURLWithPath: "/missing.mov")))
        try #require(model.errorMessage != nil)
        try await wait(for: "disabled menus") { !menus.values.canEdit }
        model.dismissError()
        try await wait(for: "enabled menus") { menus.values.canEdit }
    }

    @Test func spacePressesOnlyAFocusedControl() {
        func isFocused(_ responder: NSResponder, keyboardNavigation: Bool = true) -> Bool {
            AppDelegate.isControlFocused(responder, keyboardNavigation: keyboardNavigation)
        }
        #expect(isFocused(NSButton()))
        #expect(!isFocused(NSButton(), keyboardNavigation: false))
        // These have the focus otherwise, and Space plays or pauses.
        #expect(!isFocused(NSOutlineView()))
        #expect(!isFocused(NSWindow()))
    }

    private func event(_ keyCode: UInt16, _ characters: String, _ modifiers: NSEvent.ModifierFlags = [],
                       in window: NSWindow) throws -> NSEvent {
        let event = try #require(keyEvent(characters, keyCode: keyCode, modifiers: modifiers, in: window))
        try #require(event.window === window)
        return event
    }

    /// Space works even if the slider in the popover has the focus, because Space can't press a slider.
    @Test func onlySpaceWorksInAPopover() async throws {
        final class FocusableControl: NSControl {
            override var acceptsFirstResponder: Bool { true }
        }
        final class FocusableList: NSTableView {
            override var acceptsFirstResponder: Bool { true }
        }
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 300, height: 200),
                              styleMask: [.titled, .miniaturizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.orderFront(nil)
        defer { window.close() }
        let popover = NSPopover()
        popover.animates = false
        popover.contentViewController = NSViewController()
        let slider = FocusableControl(frame: NSRect(x: 0, y: 0, width: 100, height: 50))
        popover.contentViewController?.view = slider
        popover.show(relativeTo: .zero, of: try #require(window.contentView), preferredEdge: .maxY)
        defer { popover.close() }
        let popoverWindow = try #require(popover.contentViewController?.view.window)
        let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 100, height: 100), styleMask: .titled,
                            backing: .buffered, defer: false)
        panel.isReleasedWhenClosed = false
        panel.orderFront(nil)
        defer { panel.close() }

        func handles(_ keyCode: UInt16, _ characters: String, in window: NSWindow,
                     keyboardNavigation: Bool = false) throws -> Bool {
            try AppDelegate().shouldHandle(event(keyCode, characters, in: window),
                                           keyboardNavigation: keyboardNavigation)
        }
        // The keys usually go to the window behind the popover.
        #expect(try handles(49, " ", in: window))
        #expect(try !handles(1, "s", in: window))
        #expect(try !handles(123, "\u{F702}", in: window))
        #expect(try handles(49, " ", in: popoverWindow))
        #expect(try !handles(1, "s", in: popoverWindow))
        #expect(try !handles(123, "\u{F702}", in: popoverWindow))
        // Such as the Open dialog.
        #expect(try !handles(49, " ", in: panel))

        try #require(popoverWindow.makeFirstResponder(slider))
        #expect(try handles(49, " ", in: popoverWindow, keyboardNavigation: true))
        #expect(try !handles(123, "\u{F702}", in: popoverWindow, keyboardNavigation: true))
        // The window then has a focused view as well.
        let control = FocusableControl(frame: NSRect(x: 0, y: 0, width: 100, height: 50))
        window.contentView?.addSubview(control)
        try #require(window.makeFirstResponder(control))
        #expect(try handles(49, " ", in: window, keyboardNavigation: true))

        // The arrows are for the slider, but not for the list behind the popover.
        let down = try event(125, "\u{F701}", [.function, .numericPad], in: window)
        #expect(!AppDelegate().isForListBehindPopover(down))
        let list = FocusableList()
        window.contentView?.addSubview(list)
        try #require(window.makeFirstResponder(list) && window.firstResponder === list)
        #expect(AppDelegate().isForListBehindPopover(down))
        // With Option, it would select the last segment.
        let optionDown = try event(125, "\u{F701}", [.option, .function, .numericPad], in: window)
        #expect(AppDelegate().isForListBehindPopover(optionDown))
        // As the commands of VoiceOver.
        let voiceOver = try event(125, "\u{F701}", [.control, .option, .function, .numericPad], in: window)
        #expect(!AppDelegate().isForListBehindPopover(voiceOver))
        #expect(try !AppDelegate().isForListBehindPopover(event(53, "\u{1B}", in: window)))
        #expect(try !AppDelegate().isForListBehindPopover(event(12, "q", .command, in: window)))
        // With the Globe key, for full screen.
        #expect(try !AppDelegate().isForListBehindPopover(event(3, "f", .function, in: window)))
        try #require(window.makeFirstResponder(control))

        // Without a popover, controls in the window are still pressed, and all shortcuts work.
        popover.close()
        try #require(!window.hasOpenPopover)
        #expect(!AppDelegate().isForListBehindPopover(down))
        #expect(try !handles(49, " ", in: window, keyboardNavigation: true))
        #expect(try handles(49, " ", in: window))
        #expect(try handles(1, "s", in: window))
        #expect(try handles(123, "\u{F702}", in: window))
    }

    @Test func thePlaybackVolumeIsRemembered() throws {
        let suite = "kerf-test-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }
        let model = EditorModel(defaults: defaults)
        #expect(model.playbackVolume.level == 1)
        #expect(model.player.volume == 1)

        model.playbackVolume.level = 0.25
        #expect(model.player.volume == 0.25)
        // After the next launch.
        let next = EditorModel(defaults: defaults)
        #expect(next.playbackVolume.level == 0.25)
        #expect(next.player.volume == 0.25)

        // Anything can be in the settings.
        defaults.set(7.5, forKey: PlaybackVolume.key)
        #expect(EditorModel(defaults: defaults).player.volume == 1)
    }

    /// Not the default on macOS.
    @Test func theDisplayStaysAwakeDuringPlayback() {
        #expect(model.player.preventsDisplaySleepDuringVideoPlayback)
    }

    @Test func webLinksAreRefused() throws {
        #expect(!model.open(try #require(URL(string: "https://example.invalid/a.mp4"))))
        #expect(beepCount == 1)
    }

    @Test func aVideoOpensDespiteAWebLinkBeforeIt() async throws {
        let link = try #require(URL(string: "https://example.invalid/a.mp4"))
        let folder = try TestVideo.makeTemporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let other = folder.appendingPathComponent("other.mp4")
        try FileManager.default.copyItem(at: source, to: other)
        #expect(model.open([link, other]))
        guard beepCount == 0 else { return }
        try await wait(for: "the video") { model.url == other }
        #expect(model.errorMessage == nil)
        #expect(!model.open([link]))
        #expect(beepCount == 1)
    }

    // MARK: Cut points

    @Test func cutPointsDuringPlaybackUseThePlayersOwnTime() async throws {
        try await waitForPlayer()
        model.togglePlay()
        try await wait(for: "playback") { model.currentTime >= 0.2 }
        let before = playUnreported()
        model.setEnd()
        let after = model.player.currentTime().seconds
        model.player.pause()
        #expect((before...after).contains(model.segments[0].end))
    }

    @Test func setStartAndSetEndUseThePlayhead() {
        model.seek(to: 0.5)
        model.setStart()
        model.seek(to: 1.5)
        model.setEnd()

        #expect(beepCount == 0)

        #expect(isApproximately(model.segments[0].start, 0.5, tolerance: 0.001))
        #expect(isApproximately(model.segments[0].end, 1.5, tolerance: 0.001))
    }

    @Test func endBeforeStartIsIgnored() {
        let originalEnd = model.segments[0].end
        model.seek(to: 1.0)
        model.setStart()
        model.seek(to: 0.5)
        model.setEnd()

        #expect(model.segments[0].end == originalEnd)
        #expect(beepCount == 1)
    }

    @Test func startAfterEndIsIgnored() {
        model.seek(to: 1.0)
        model.setEnd()
        model.seek(to: 1.5)
        model.setStart()

        #expect(model.segments[0].start == 0)
        #expect(beepCount == 1)
    }

    @Test func segmentsCanBeOneFrameLong() {
        for i in 0..<58 {
            model.segments = [Segment(start: 0, end: model.duration, colorIndex: 0)]
            model.selectedSegmentID = model.segments[0].id
            model.seek(to: 0)
            model.stepFrame(i)
            model.setStart()
            model.stepFrame(1)
            model.setEnd()
            #expect(isApproximately(model.segments[0].duration, frame, tolerance: 0.0001), "frame \(i)")
        }
        #expect(beepCount == 0)

        // Shorter than a frame is still refused.
        model.seek(to: model.segments[0].start + frame / 2)
        model.setEnd()
        #expect(beepCount == 1)
    }

    @Test func theRestOfAFrameIsTooShortForASegment() {
        let id = model.segments[0].id
        let start = 11 * frame - 0.0005
        model.seek(to: start)
        model.setStart()
        model.stepFrame(1)
        model.setEnd()
        #expect(beepCount == 1)
        #expect(model.segments[0].end == model.duration)
        model.moveEdge(of: id, end: 0)
        #expect(isApproximately(model.segments[0].duration, frame, tolerance: 0.0001))

        // The next frame is long enough.
        model.seek(to: 11 * frame)
        model.stepFrame(1)
        model.setEnd()
        #expect(beepCount == 1)
        #expect(isApproximately(model.segments[0].end, 12 * frame, tolerance: 0.0001))
    }

    @Test func theLastFrameCanBeAddedAndSplitOff() {
        model.seek(to: model.duration)
        model.stepFrame(-1)
        model.splitSelectedSegment()
        #expect(model.segments.count == 2)
        model.deleteSelectedSegment()
        model.addSegment()
        #expect(model.segments.count == 2)
        #expect(beepCount == 0)
    }

    // MARK: Segment editing

    @Test func splittingCreatesTwoAdjacentSegments() {
        model.seek(to: 1.0)
        model.splitSelectedSegment()

        #expect(model.segments.count == 2)
        #expect(isApproximately(model.segments[0].end, 1.0, tolerance: 0.001))
        #expect(isApproximately(model.segments[1].start, 1.0, tolerance: 0.001))
        #expect(model.segments[1].end == model.duration)
        #expect(model.selectedSegmentID == model.segments[1].id)
    }

    /// Side by side, they would look like one.
    @Test func newSegmentsDoNotHaveTheColorOfTheirNeighbors() throws {
        func split(_ i: Int) {
            let segment = model.segments[i]
            model.selectSegment(segment.id, seek: false)
            model.seek(to: (segment.start + segment.end) / 2)
            model.splitSelectedSegment()
        }
        // More segments than colors, in an order that would put the same ones side by side.
        for _ in 0..<4 { split(0) }
        for i in [4, 4, 4, 4, 3, 3, 2, 2, 0, 0, 0] { split(i) }
        try #require(model.segments.count > Segment.palette.count)
        for (left, right) in zip(model.segments, model.segments.dropFirst()) {
            #expect(left.color != right.color)
        }
    }

    /// The other part isn't next to it in the list when another segment starts in between.
    @Test func splittingAnOverlappedSegmentGivesTheNewPartAnotherColor() throws {
        // The color that comes next, after the one of the segment made on opening.
        let next = 1
        let end = model.duration
        model.segments = [Segment(start: 0, end: end, colorIndex: next),
                          Segment(start: end / 4, end: end, colorIndex: 5)]
        model.selectSegment(model.segments[0].id, seek: false)
        model.seek(to: end / 2)
        model.splitSelectedSegment()

        try #require(model.segments.count == 3)
        #expect(model.segments[0].color != model.segments[2].color)
        #expect(model.segments[1].color != model.segments[2].color)
    }

    /// There aren't enough colors then.
    @Test func segmentsCanOverlapMoreThanThereAreColors() {
        model.segments = Segment.palette.indices.map { Segment(start: 0, end: model.duration, colorIndex: $0) }
        model.addSegment()
        #expect(model.segments.count == Segment.palette.count + 1)
    }

    @Test func splittingAtAnEdgeDoesNothing() {
        model.seek(to: 0)
        model.splitSelectedSegment()
        #expect(model.segments.count == 1)
        #expect(beepCount == 1)
    }

    @Test func splitKeepsTheEnabledState() {
        model.segments[0].isEnabled = false
        model.seek(to: 1.0)
        model.splitSelectedSegment()
        #expect(model.segments.allSatisfy { !$0.isEnabled })
    }

    @Test func newSegmentEndsAtTheNextSegmentStart() {
        model.seek(to: 1.0)
        model.setStart()                     // [1.0, 2.0]
        model.seek(to: 0.25)
        model.addSegment()                   // [0.25, 1.0]

        #expect(model.segments.count == 2)
        let added = model.selectedSegment
        #expect(isApproximately(added?.start ?? -1, 0.25, tolerance: 0.001))
        #expect(isApproximately(added?.end ?? -1, 1.0, tolerance: 0.001))
        #expect(model.segments.map(\.start) == model.segments.map(\.start).sorted())
    }

    @Test func newSegmentNeverCoversTheNextOne() {
        model.segments = [Segment(start: 1, end: 1.5, colorIndex: 0)]
        // In the middle of the last frame before it.
        model.seek(to: 1 - 0.6 * frame)
        model.addSegment()
        #expect(beepCount == 1)
        #expect(model.segments.count == 1)

        model.seek(to: 1)
        model.stepFrame(-1)
        model.addSegment()
        #expect(beepCount == 1)
        #expect(model.segments.count == 2)
        #expect(model.segments[0].end == 1)
    }

    @Test func newSegmentAtTheVeryEndIsRejected() {
        model.seek(to: model.duration)
        model.addSegment()
        #expect(model.segments.count == 1)
        #expect(beepCount == 1)
    }

    @Test func deletingSelectsTheNeighbor() {
        model.seek(to: 1.0)
        model.splitSelectedSegment()
        let first = model.segments[0].id

        model.deleteSelectedSegment()

        #expect(model.segments.count == 1)
        #expect(model.selectedSegmentID == first)
    }

    /// A segment can be deleted between pressing and releasing the mouse on it.
    @Test func selectingADeletedSegmentKeepsTheSelection() throws {
        model.seek(to: 1.0)
        model.splitSelectedSegment()
        let deleted = try #require(model.selectedSegmentID)
        model.deleteSelectedSegment()
        model.selectSegment(deleted, seek: false)
        #expect(model.selectedSegmentID == model.segments[0].id)
    }

    @Test func deletingAnotherSegmentKeepsTheSelection() throws {
        for time in [1.0, 1.5] {
            model.seek(to: time)
            model.splitSelectedSegment()
        }
        let ids = model.segments.map(\.id)
        try #require(ids.count == 3)
        model.selectSegment(ids[0], seek: false)

        model.deleteSegment(ids[1])
        #expect(model.segments.map(\.id) == [ids[0], ids[2]])
        #expect(model.selectedSegmentID == ids[0])
    }

    /// The list's context menu can stay open while another video replaces the segments.
    @Test func actionsOnASegmentThatIsGoneLeaveTheOthersAlone() async throws {
        let old = try #require(model.selectedSegmentID)
        await model.load(source)
        let segments = model.segments
        let selected = try #require(model.selectedSegmentID)
        try #require(selected != old)
        model.seek(to: 0.5)

        model.jumpToEnd(of: old)
        model.deleteSegment(old)
        model.setEnabled(false, for: old)
        #expect(model.currentTime == 0.5)
        #expect(model.segments == segments)
        #expect(model.selectedSegmentID == selected)
    }

    @Test func jumpingToTheEndOfASegmentSelectsIt() {
        model.seek(to: 1.0)
        model.splitSelectedSegment()
        let first = model.segments[0].id
        #expect(model.selectedSegmentID != first)

        model.seek(to: 0)
        model.jumpToEnd(of: first)
        #expect(model.selectedSegmentID == first)
        #expect(model.currentTime == 1.0)
    }

    @Test func deletingTheLastSegmentClearsSelectionAndDisablesExport() {
        model.deleteSelectedSegment()
        #expect(model.segments.isEmpty)
        #expect(model.selectedSegmentID == nil)
        #expect(!model.canExport)
    }

    @Test func disabledSegmentsAreNotExported() {
        model.seek(to: 1.0)
        model.splitSelectedSegment()
        model.segments[0].isEnabled = false

        #expect(model.enabledSegments.count == 1)
        #expect(model.enabledSegments[0].id == model.segments[1].id)
        #expect(model.canExport)

        model.segments[1].isEnabled = false
        #expect(!model.canExport)
    }

    @Test func settingTheStartKeepsTheListInOrder() {
        model.seek(to: 1.0)
        model.splitSelectedSegment()
        let (first, second) = (model.segments[0].id, model.segments[1].id)
        model.selectSegment(first, seek: false)
        model.seek(to: 0.5)
        model.setStart()
        #expect(model.segments.map(\.id) == [first, second])

        model.selectSegment(second, seek: false)
        model.seek(to: 0.2)
        model.setStart()
        #expect(model.segments.map(\.id) == [second, first])
        #expect(model.selectedSegmentID == second)
    }

    @Test func movingEdgesIsClampedToTheVideoAndMinimumLength() {
        let id = model.segments[0].id

        model.moveEdge(of: id, start: -5)
        #expect(model.segments[0].start == 0)

        model.moveEdge(of: id, end: 99)
        #expect(model.segments[0].end == model.duration)

        model.moveEdge(of: id, start: 99)
        #expect(isApproximately(model.segments[0].start, model.duration - frame, tolerance: 0.0001))
    }

    /// Rounding allows segments slightly under a frame, at the ends of the video too.
    @Test func movingAnEdgeOfAVeryShortSegmentStaysInsideTheVideo() {
        let short = 0.96 * frame
        model.segments = [Segment(start: 0, end: short, colorIndex: 0),
                          Segment(start: model.duration - short, end: model.duration, colorIndex: 1)]
        model.moveEdge(of: model.segments[0].id, start: 1)
        #expect(model.segments[0].start == 0)
        model.moveEdge(of: model.segments[1].id, end: 1)
        #expect(model.segments[1].end == model.duration)
    }

    // MARK: Navigation

    @Test func seekingIsClampedToTheVideo() {
        model.seek(to: -1)
        #expect(model.currentTime == 0)
        model.seek(to: 99)
        #expect(model.currentTime == model.duration)
    }

    @Test func seekingRightAfterOpeningIsKept() async throws {
        await model.load(source)
        model.seek(to: 1)
        try await waitForPlayer()
        try await Task.sleep(nanoseconds: 300_000_000)
        #expect(isApproximately(model.currentTime, 1, tolerance: 0.001))
        #expect(isApproximately(model.player.currentTime().seconds, 1, tolerance: 0.001))

        // The seek counts as finished, so playback reports its time.
        model.togglePlay()
        try await wait(for: "playback") { model.currentTime >= 1.1 }
        model.player.pause()
    }

    @Test func scrubbingEndsAtTheLastPosition() async throws {
        try await waitForPlayer()
        for i in 1...30 {
            model.scrub(to: Double(i) * 0.05)
            #expect(isApproximately(model.currentTime, Double(i) * 0.05, tolerance: 0.0001))
            if i % 5 == 0 { try await Task.sleep(nanoseconds: 5_000_000) }
        }
        // Snapshots use this time, even before the seeks finish.
        #expect(isApproximately(model.playerTime.seconds, 1.5, tolerance: 0.001))
        try await wait(for: "seek") { isApproximately(model.player.currentTime().seconds, 1.5, tolerance: 0.001) }
        #expect(isApproximately(model.currentTime, 1.5, tolerance: 0.001))
    }

    /// Pausing reports the time before the seek, which must not replace the new one.
    @Test func seekingDuringPlaybackNeverGoesBackToTheOldTime() async throws {
        try await waitForPlayer()
        model.togglePlay()
        try await wait(for: "playback") { model.currentTime >= 0.2 }

        let target = model.currentTime + 1
        var times: [Double] = []
        let observation = model.playhead.$time.dropFirst().sink { times.append($0) }
        defer { observation.cancel() }
        model.seek(by: 1)
        try await Task.sleep(nanoseconds: 500_000_000)
        // The player may be slightly ahead of the time it last reported.
        #expect(!times.isEmpty)
        #expect(times.allSatisfy { $0 >= target - 0.001 }, "\(times)")

        // Playback reports its time again afterwards.
        model.togglePlay()
        try await wait(for: "playback after the seek") { model.currentTime >= target + 0.1 }
        model.player.pause()
    }

    /// Holding an arrow key down asks for the next frame before the last one is shown.
    @Test func seeksWaitForARunningOneAndEndAtTheLastPosition() async throws {
        try await waitForPlayer()
        model.seek(to: 0.5)
        model.seek(to: 1)
        model.stepFrame(1)
        // The first seek isn't interrupted.
        #expect(isApproximately(model.player.currentTime().seconds, 0.5, tolerance: 0.001))
        let end = 1 + frame
        #expect(isApproximately(model.currentTime, end, tolerance: 0.001))
        try await wait(for: "seek") { isApproximately(model.player.currentTime().seconds, end, tolerance: 0.001) }
        #expect(isApproximately(model.currentTime, end, tolerance: 0.001))
    }

    @Test func playingDuringSeeksStartsFromTheLastPosition() async throws {
        try await waitForPlayer()
        model.seek(to: 1.5)
        model.seek(to: model.duration)
        model.togglePlay()
        var times: [Double] = []
        let observation = model.playhead.$time.sink { times.append($0) }
        defer { observation.cancel() }
        try await wait(for: "playback") { model.currentTime >= 0.2 }
        model.player.pause()
        #expect(times.allSatisfy { $0 < 1 }, "\(times)")
    }

    /// A frame can be shorter than a hundredth of a second.
    @Test func theLastFramesOfAFastVideoCanBePlayed() async throws {
        let video = try await TestVideo.make(seconds: 1, frameDuration: CMTime(value: 1, timescale: 240))
        defer { try? FileManager.default.removeItem(at: video) }
        await model.load(video)
        try await waitForPlayer()
        model.seek(to: model.duration)
        model.stepFrame(-1)
        model.stepFrame(-1)
        let time = model.currentTime
        try #require(time > model.duration - 0.01 && time < model.duration)
        model.togglePlay()
        #expect(model.currentTime >= time)
        model.player.pause()

        model.seek(to: model.duration)
        model.togglePlay()
        #expect(model.currentTime == 0)
        model.player.pause()
    }

    @Test func goingToTheEndAndBackDuringPlaybackKeepsPlaying() async throws {
        try await waitForPlayer()
        model.togglePlay()
        try await wait(for: "playback") { model.isPlaying && model.currentTime >= 0.1 }
        model.seek(to: model.duration)
        model.seek(to: 0)
        try await wait(for: "playback from the start") { (0.2..<1).contains(model.currentTime) }
        #expect(model.player.timeControlStatus != .paused)
        model.player.pause()
    }

    /// After a seek to the end during playback, the player reports a time slightly after it.
    @Test func theEndReachedDuringPlaybackIsTheEndOfTheVideo() async throws {
        // Not a round number of seconds, for which the player may report the exact end.
        let video = try await TestVideo.make(seconds: 1.7)
        defer { try? FileManager.default.removeItem(at: video) }
        await model.load(video)
        try await waitForPlayer()
        var latest = 0.0
        let observation = model.playhead.$time.sink { latest = max(latest, $0) }
        defer { observation.cancel() }
        model.togglePlay()
        try await wait(for: "playback") { model.isPlaying && model.currentTime >= 0.1 }
        model.seek(to: model.duration)
        try await wait(for: "the end") { model.player.timeControlStatus == .paused }
        // The last time may still be on its way.
        try await Task.sleep(for: .milliseconds(100))
        #expect(latest == model.duration)

        model.setEnd()
        #expect(model.segments[0].end == model.duration)
    }

    /// Holding Home or End asks for the same time again and again.
    @Test func repeatingASeekDuringPlaybackDoesNotRestartIt() async throws {
        try await waitForPlayer()
        model.togglePlay()
        try await wait(for: "playback") { model.isPlaying && model.currentTime >= 0.1 }
        var jumps = 0
        let observation = NotificationCenter.default
            .publisher(for: AVPlayerItem.timeJumpedNotification, object: model.player.currentItem)
            .receive(on: DispatchQueue.main)
            .sink { _ in jumps += 1 }
        defer { observation.cancel() }
        for _ in 0..<5 { model.seek(to: 1) }
        try await wait(for: "playback after the seek") { model.currentTime >= 1.1 }
        model.player.pause()
        #expect(jumps == 1)
    }

    enum Navigation: CaseIterable { case frame, second, keyframe }

    @Test(arguments: Navigation.allCases)
    func navigatingDuringPlaybackStartsFromThePlayersOwnTime(by navigation: Navigation) async throws {
        try await waitForPlayer()
        try await waitForKeyframes()
        // The keyframe at 0.5 s passes while the time isn't reported.
        model.seek(to: 0.3)
        model.togglePlay()
        try await wait(for: "playback") { model.isPlaying && model.currentTime >= 0.42 }
        let before = playUnreported()
        switch navigation {
        case .frame:
            model.stepFrame(1)
            #expect(model.currentTime > before)
        case .second:
            model.seek(by: 1)
            #expect(model.currentTime >= before + 1)
        case .keyframe:
            model.jumpToKeyframe(forward: true)
            #expect(model.currentTime > before)
        }
    }

    @Test func steppingMovesByWholeFrames() {
        model.seek(to: 0)
        model.stepFrame(3)
        #expect(isApproximately(model.currentTime, 3 * frame, tolerance: 0.0001))
        model.stepFrame(-1)
        #expect(isApproximately(model.currentTime, 2 * frame, tolerance: 0.0001))
    }

    @Test func steppingFromTheMiddleOfAFrameDoesNotSkipOne() {
        model.seek(to: 10.7 * frame)
        model.stepFrame(1)
        #expect(isApproximately(model.currentTime, 11 * frame, tolerance: 0.0001))
        model.seek(to: 10.3 * frame)
        model.stepFrame(-1)
        #expect(isApproximately(model.currentTime, 9 * frame, tolerance: 0.0001))
    }

    @Test func steppingStopsAtBothEnds() {
        model.seek(to: 0)
        model.stepFrame(-1)
        #expect(model.currentTime == 0)

        model.seek(to: model.duration - frame)
        model.stepFrame(1)
        #expect(model.currentTime == model.duration)
        model.stepFrame(1)
        #expect(model.currentTime == model.duration)
        model.stepFrame(-1)
        #expect(isApproximately(model.currentTime, model.duration - frame, tolerance: 0.0001))
    }

    @Test func jumpsBetweenKeyframes() async throws {
        try await waitForKeyframes()
        let keyframes = model.keyframes
        try #require(keyframes.count >= 2)
        let second = keyframes[1]

        model.seek(to: second + 0.1)
        model.jumpToKeyframe(forward: false)
        #expect(isApproximately(model.currentTime, second, tolerance: 0.001))

        model.jumpToKeyframe(forward: false)
        #expect(isApproximately(model.currentTime, keyframes[0], tolerance: 0.001))

        model.jumpToKeyframe(forward: true)
        #expect(isApproximately(model.currentTime, second, tolerance: 0.001))
    }

    @Test func playbackGoesOnWithoutAKeyframeToJumpTo() async throws {
        try await waitForKeyframes()
        model.seek(to: try #require(model.keyframes.last))
        model.togglePlay()
        try await wait(for: "playback") { model.isPlaying }
        var beeps = 0
        model.beep = { beeps += 1 }
        model.jumpToKeyframe(forward: true)
        #expect(beeps == 1)
        #expect(model.player.timeControlStatus != .paused)

        model.jumpToKeyframe(forward: false)
        #expect(model.player.timeControlStatus == .paused)
    }

    /// The Finder shows a colon in a file's name as a slash.
    @Test func namesAreShownAsInTheFinder() {
        let file = URL(fileURLWithPath: "/Videos/9:11.mov")
        #expect(file.shownName == "9/11.mov")
        #expect(ExportResult.finished([file]).message == "9/11.mov")
        #expect(ExportResult.finishedWithEarlyFrame(file, at: 1).message.contains("9/11.mov"))
    }

    // MARK: Export ranges

    @Test func keyframeCutSnapsBackToThePreviousKeyframe() async throws {
        try await waitForKeyframes()
        let keyframes = model.keyframes
        try #require(keyframes.count >= 2)
        let second = keyframes[1]

        let segment = Segment(start: second + 0.1, end: 1.9, colorIndex: 0)
        let keyframeRange = model.exportRange(for: segment, cutMode: .keyframe)
        let preciseRange = model.exportRange(for: segment, cutMode: .precise)

        #expect(isApproximately(keyframeRange.start.seconds, second, tolerance: 0.001))
        #expect(isApproximately(preciseRange.start.seconds, second + 0.1, tolerance: 0.001))
        #expect(isApproximately(keyframeRange.end.seconds, 1.9, tolerance: 0.001))
        #expect(isApproximately(preciseRange.end.seconds, 1.9, tolerance: 0.001))
    }

    @Test func preciseCutStartsExactlyAtTheSegmentStart() async throws {
        try await waitForKeyframes()
        let keyframes = model.keyframes
        try #require(keyframes.count >= 3)
        let second = keyframes[1]
        // Three frames past a keyframe, so a keyframe cut and a precise cut start differently.
        let start = second + 3 * frame
        let segment = Segment(start: start, end: keyframes[2] + 3 * frame, colorIndex: 0)

        let folder = try TestVideo.makeTemporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let asset = AVURLAsset(url: source)

        let precise = folder.appendingPathComponent("precise.mov")
        try await Exporter.export(asset: asset, timeRange: model.exportRange(for: segment, cutMode: .precise),
                                  to: precise, fileType: .mov) { _ in }
        let keyframe = folder.appendingPathComponent("keyframe.mov")
        try await Exporter.export(asset: asset, timeRange: model.exportRange(for: segment, cutMode: .keyframe),
                                  to: keyframe, fileType: .mov) { _ in }

        // Duration: precise is the segment length; keyframe includes the pre-roll from the keyframe.
        #expect(isApproximately(try await TestVideo.duration(of: precise), segment.duration, tolerance: frame))
        #expect(isApproximately(try await TestVideo.duration(of: keyframe), segment.end - second, tolerance: frame))

        // First displayed frame: precise shows the frame at the segment start, keyframe the keyframe.
        // Compared with the source's own frames, since H.264 color conversion shifts the raw gray values.
        let sourceAtStart = try await TestVideo.grayLevel(of: source, at: CMTime(seconds: start, preferredTimescale: 600))
        let sourceAtKeyframe = try await TestVideo.grayLevel(of: source, at: CMTime(seconds: second, preferredTimescale: 600))
        try #require(abs(sourceAtStart - sourceAtKeyframe) > 6, "Test frames must be distinguishable")
        let preciseFirst = try await TestVideo.grayLevel(of: precise)
        let keyframeFirst = try await TestVideo.grayLevel(of: keyframe)
        #expect(abs(preciseFirst - sourceAtStart) <= 2, "precise first frame \(preciseFirst), expected \(sourceAtStart)")
        #expect(abs(keyframeFirst - sourceAtKeyframe) <= 2, "keyframe first frame \(keyframeFirst), expected \(sourceAtKeyframe)")

        // Still a stream copy, not a re-encode.
        #expect(try await TestVideo.videoCodec(of: precise) == kCMVideoCodecType_H264)
    }

    /// The system plays such a video from its first keyframe, but not from later ones.
    @Test func exportsThatMayNotPlayOnMacAreNoticed() async throws {
        let folder = try TestVideo.makeTemporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        #expect(model.playbackOnMac(mode: .separate, cutMode: .precise) != .mayNotPlay)
        let video = try TestVideo.makeWithOpenKeyframes(in: folder)
        try #require(await model.load(video))
        try await waitForKeyframes()
        try #require(model.keyframeTimes.count == 3)

        func expect(_ start: Double, _ end: Double, mayNotPlay: Bool, _ cutMode: CutMode = .precise) {
            model.segments = [Segment(start: start, end: end, colorIndex: 0)]
            for mode in [ExportMode.separate, .merge] {
                #expect((model.playbackOnMac(mode: mode, cutMode: cutMode) == .mayNotPlay) == mayNotPlay, "\(start) to \(end)")
            }
        }
        expect(0, 1, mayNotPlay: false)
        expect(0.1, 0.25, mayNotPlay: false)
        expect(0.1, 1, mayNotPlay: true)
        expect(0.1, 1, mayNotPlay: false, .keyframe)
        expect(0.5, 0.6, mayNotPlay: true)
        expect(0.5, 1, mayNotPlay: true, .keyframe)

        // Two parts that go on without a cut play like one.
        model.segments = [Segment(start: 0, end: 0.5, colorIndex: 0), Segment(start: 0.5, end: 1, colorIndex: 1)]
        #expect(model.playbackOnMac(mode: .merge, cutMode: .precise) != .mayNotPlay)
        #expect(model.playbackOnMac(mode: .separate, cutMode: .precise) == .mayNotPlay)

        // The picture may start after the sound.
        let late = folder.appendingPathComponent("late.mov")
        try await TestVideo.combine([(video, .video)], to: late) { _, track in
            track.insertEmptyTimeRange(CMTimeRange(start: .zero, duration: CMTime(value: 1, timescale: 2)))
        }
        let lateModel = EditorModel()
        try #require(await lateModel.load(late))
        try await wait(for: "keyframes") { !lateModel.isScanningKeyframes }
        try #require(lateModel.keyframeTimes.first.map { $0.seconds > 0.4 } == true)
        #expect(lateModel.playbackOnMac(mode: .separate, cutMode: .precise) != .mayNotPlay)
        lateModel.segments = [Segment(start: 0.7, end: 1.5, colorIndex: 0)]
        #expect(lateModel.playbackOnMac(mode: .separate, cutMode: .precise) == .mayNotPlay)

        // At a changed speed, the times of keyframes are rounded.
        let slow = folder.appendingPathComponent("slow.mov")
        try FileManager.default.copyItem(at: video, to: slow)
        let movie = AVMutableMovie(url: slow)
        movie.scale(CMTimeRange(start: .zero, duration: try await movie.load(.duration)),
                    toDuration: CMTime(value: 1020, timescale: 600))
        try movie.writeHeader(to: slow, fileType: .mov, options: .addMovieHeaderToDestination)
        for file in [video, slow] {
            try #require(await model.load(file))
            try await waitForKeyframes()
            try #require(model.keyframeTimes.count == 3)
            let keyframe = model.keyframeTimes[1].seconds
            expect(0.1, keyframe, mayNotPlay: false)
            // Its frame is already in the export.
            expect(0.1, keyframe + 0.0009, mayNotPlay: true)
        }

        // So that the note can go if a later system can play them.
        let output = folder.appendingPathComponent("cut.mov")
        try await Exporter.export(asset: AVURLAsset(url: video), timeRange: range(0.5, 1), to: output, fileType: .mov) { _ in }
        await #expect(throws: (any Error).self) { try await TestVideo.grayLevel(of: output, at: CMTime(value: 1, timescale: 10)) }
    }

    // MARK: Merge ranges

    /// A few frames before the marked start that play after a precise cut too aren't blamed on the keyframe cut.
    @Test func onlyWhatAPreciseCutHidesIsALeadIn() async throws {
        let video = try await TestVideo.make(seconds: 2, frameTimes: (0..<60).map { $0 * 20 },
                                             withOpenGOPs: true, codec: .hevc)
        defer { try? FileManager.default.removeItem(at: video) }
        try TestVideo.hideKeyframeKinds(in: video)
        let model = EditorModel()
        model.scanForKeyframes = { _, _ in throw CocoaError(.fileReadCorruptFile) }
        try #require(await model.load(video))
        try await wait(for: "the scan") { model.areKeyframesUnavailable }
        let segments = (1..<45).map { Segment(start: Double($0) / 30, end: 5.0 / 3, colorIndex: 0) }
        model.segments = try [#require(segments.first {
            model.segments = [$0]
            return model.startsSomeEarlier(mode: .separate, cutMode: .keyframe)
        })]
        for mode in [ExportMode.separate, .merge] {
            #expect(model.longestLeadIn(mode: mode) == 0)
        }
    }

    /// The frames just before a keyframe need the GOP before, which the system leaves out of an export.
    @Test func cutsJustBeforeAKeyframeOfAnOpenGOPStartWithAPicture() async throws {
        let source = try await TestVideo.make(seconds: 2, frameTimes: (0..<60).map { $0 * 20 },
                                              withOpenGOPs: true, codec: .hevc)
        let folder = try TestVideo.makeTemporaryFolder()
        defer {
            try? FileManager.default.removeItem(at: source)
            try? FileManager.default.removeItem(at: folder)
        }
        let known = EditorModel()
        try #require(await known.load(source))
        let hidden = folder.appendingPathComponent("hidden.mov")
        try FileManager.default.copyItem(at: source, to: hidden)
        try TestVideo.hideKeyframeKinds(in: hidden)
        let model = EditorModel()
        try #require(await model.load(hidden))
        let asset = try #require(model.asset)
        func time(_ frame: Int) -> CMTime { CMTime(value: CMTimeValue(frame * 20), timescale: 600) }
        func segment(_ start: Int, _ end: Int) -> Segment {
            Segment(start: time(start).seconds, end: time(end).seconds, colorIndex: 0)
        }
        func range(_ frame: Int, in model: EditorModel) -> CMTimeRange {
            model.exportRange(for: segment(frame, 50), cutMode: .precise)
        }
        func start(_ frame: Int) -> CMTime { range(frame, in: model).start }

        let moved = (1..<45).filter { start($0) != time($0) }
        try #require(!moved.isEmpty, "The video has no open GOPs")
        // The options say so.
        let late = try #require(moved.last)
        for mode in [ExportMode.separate, .merge] {
            model.segments = [segment(late, 50)]
            #expect(model.startsSomeEarlier(mode: mode, cutMode: .precise))
            model.segments = [segment(0, 50)]
            #expect(!model.startsSomeEarlier(mode: mode, cutMode: .precise))
        }
        // The system exports these frames if the file says what kind of keyframe comes after them.
        for frame in 1..<45 {
            #expect(range(frame, in: known).start == time(frame))
        }
        for frame in moved {
            #expect(start(frame) < time(frame) && start(frame) >= time(frame - 4))
            #expect(!moved.contains { time($0) == start(frame) })
        }

        // One that has to start earlier, and the next that doesn't.
        let cut = try #require(moved.last)
        for frame in [cut, cut + 1] {
            let output = folder.appendingPathComponent("\(frame).mov")
            try await Exporter.export(asset: asset, timeRange: range(frame, in: model), to: output, fileType: .mov) { _ in }
            try await expectSameFrame(in: output, at: 0, as: hidden, at: start(frame).seconds)
        }

        // Where one range goes right on, nothing plays twice. A smaller gap is closed at most.
        #expect(model.merge([segment(5, cut), segment(cut, 50)], cutMode: .precise).ranges.map(\.start)
            == [time(5), time(cut)])
        let first = try #require(moved.last { !moved.contains($0 - 1) })
        #expect(model.merge([segment(5, first), segment(cut, 50)], cutMode: .precise).ranges.last?.start == time(first))
        let merged = model.merge([segment(2, 5), segment(cut, 50)], cutMode: .precise)
        #expect(merged.ranges.last?.start == start(cut))
        let output = folder.appendingPathComponent("merged.mov")
        try await Exporter.exportMerged(asset: asset, ranges: merged.ranges, to: output, fileType: .mov) { _ in }
        try await expectSameFrame(in: output, at: time(3).seconds, as: hidden, at: start(cut).seconds)
    }

    @Test func mergedKeyframeCutsDoNotRepeatFrames() async throws {
        try await waitForKeyframes()
        try #require(model.keyframes.count >= 2)
        let cut = model.keyframes[1] + 0.2
        let segments = [Segment(start: 0, end: cut, colorIndex: 0),
                        Segment(start: cut, end: model.duration, colorIndex: 1)]

        let ranges = model.merge(segments, cutMode: .keyframe).ranges
        #expect(ranges.count == 1)
        #expect(ranges.first?.start == .zero)
        #expect(isApproximately(ranges.first?.end.seconds ?? -1, model.duration, tolerance: 0.001))

        #expect(model.merge(segments, cutMode: .precise).ranges.count == 2)
    }

    /// The export would leave out the timecode if there were a gap.
    @Test func aCutJustBeforeAKeyframeLeavesNoGap() async throws {
        try await waitForKeyframes()
        try #require(model.keyframes.count >= 2)
        let cut = model.keyframes[1] - 0.0003
        let merge = model.merge([Segment(start: 0, end: cut, colorIndex: 0),
                                 Segment(start: cut, end: model.duration, colorIndex: 1)], cutMode: .keyframe)
        #expect(merge.ranges.count == 1)
        #expect(merge.keptBetweenSegments == 0)
    }

    /// The second of two segments can only start from a keyframe. What lies between that and its
    /// marked start plays too, or everything between the two if there's no keyframe there.
    @Test func partsThatAMergeKeepsAreNoticed() async throws {
        try await waitForKeyframes()
        try #require(model.keyframes.count >= 3)
        let keyframe = model.keyframes[1]
        let segments = [Segment(start: 0, end: keyframe + 0.1, colorIndex: 0),
                        Segment(start: keyframe + 0.3, end: model.duration, colorIndex: 1)]
        let merge = model.merge(segments, cutMode: .keyframe)
        #expect(merge.ranges.count == 1)
        #expect(isApproximately(merge.keptBetweenSegments, 0.2, tolerance: 0.001))
        #expect(!merge.startsSomeWhereMarked)
        #expect(model.merge(segments, cutMode: .precise).keptBetweenSegments == 0)

        // The second one starts from a keyframe between the two, so only what follows that plays.
        let separate = [Segment(start: 0, end: keyframe - 0.2, colorIndex: 0),
                        Segment(start: keyframe + 0.1, end: model.duration, colorIndex: 1)]
        #expect(model.merge(separate, cutMode: .keyframe).ranges.count == 2)
        #expect(isApproximately(model.merge(separate, cutMode: .keyframe).keptBetweenSegments, 0.1, tolerance: 0.001))
        // What plays before the first one isn't between segments.
        #expect(model.merge([separate[1]], cutMode: .keyframe).keptBetweenSegments == 0)
        #expect(!model.merge(separate, cutMode: .keyframe).startsSomeWhereMarked)
    }

    @Test func segmentsThatAMergeStartsWhereMarkedAreNoticed() async throws {
        try await waitForKeyframes()
        try #require(model.keyframes.count >= 3)
        let keyframe = model.keyframes[1]
        func startsSomeWhereMarked(second start: Double) -> Bool {
            model.merge([Segment(start: 0, end: keyframe + 0.3, colorIndex: 0),
                         Segment(start: start, end: model.duration, colorIndex: 1)],
                        cutMode: .keyframe).startsSomeWhereMarked
        }
        #expect(startsSomeWhereMarked(second: keyframe + 0.1))
        // It starts there anyway.
        #expect(!startsSomeWhereMarked(second: keyframe))
    }

    @Test func mergeKeepsSeparateAndDeliberatelyOverlappingSegments() async throws {
        try await waitForKeyframes()
        try #require(model.keyframes.count >= 4)
        let last = try #require(model.keyframes.last)
        let separate = [Segment(start: 0, end: 0.3, colorIndex: 0),
                        Segment(start: last, end: model.duration, colorIndex: 1)]
        #expect(model.merge(separate, cutMode: .keyframe).ranges.count == 2)

        let overlapping = [Segment(start: 0, end: 1.5, colorIndex: 0),
                           Segment(start: 1.0, end: model.duration, colorIndex: 1)]
        #expect(model.merge(overlapping, cutMode: .keyframe).ranges.count == 2)
    }

    /// A short segment inside the first one comes between two ranges that share a GOP.
    @Test func mergedKeyframeCutsDoNotRepeatAnEarlierRange() async throws {
        try await waitForKeyframes()
        try #require(model.keyframes.count >= 3)
        let keyframe = model.keyframes[2]
        let segments = [Segment(start: 0, end: keyframe + 0.1, colorIndex: 0),
                        Segment(start: 0.1, end: 0.3, colorIndex: 1),
                        Segment(start: keyframe + 0.2, end: model.duration, colorIndex: 2)]
        let ranges = model.merge(segments, cutMode: .keyframe).ranges
        try #require(ranges.count == 3)
        #expect(isApproximately(ranges[0].end.seconds, keyframe + 0.1, tolerance: 0.001))
        #expect(isApproximately(ranges[2].start.seconds, keyframe + 0.2, tolerance: 0.001))
        #expect(isApproximately(ranges[2].end.seconds, model.duration, tolerance: 0.001))
    }

    /// The third range starts where marked. Joining the fourth to it must not move it back.
    @Test func joiningRangesDoesNotRepeatAnEarlierOne() async throws {
        try await waitForKeyframes()
        try #require(model.keyframes.count >= 3)
        let keyframe = model.keyframes[2]
        let segments = [Segment(start: 0, end: keyframe + 0.1, colorIndex: 0),
                        Segment(start: 0.1, end: 0.3, colorIndex: 1),
                        Segment(start: keyframe + 0.2, end: keyframe + 0.25, colorIndex: 2),
                        Segment(start: keyframe + 0.3, end: model.duration, colorIndex: 3)]
        let ranges = model.merge(segments, cutMode: .keyframe).ranges
        try #require(ranges.count == 3)
        #expect(isApproximately(ranges[2].start.seconds, keyframe + 0.2, tolerance: 0.001))
        #expect(isApproximately(ranges[2].end.seconds, model.duration, tolerance: 0.001))
    }

    /// The first segment lasts longer than the second, so the third can't be joined to that one.
    @Test func joiningRangesDoesNotRepeatALongerEarlierOne() async throws {
        try await waitForKeyframes()
        try #require(model.keyframes.count >= 3)
        let keyframe = model.keyframes[2]
        let segments = [Segment(start: 0, end: keyframe + 0.3, colorIndex: 0),
                        Segment(start: 0.1, end: keyframe + 0.1, colorIndex: 1),
                        Segment(start: keyframe + 0.4, end: model.duration, colorIndex: 2)]
        let ranges = model.merge(segments, cutMode: .keyframe).ranges
        try #require(ranges.count == 3)
        #expect(isApproximately(ranges[2].start.seconds, keyframe + 0.4, tolerance: 0.001))
    }

    /// Only the overlap itself plays twice, not everything since the keyframe.
    @Test func aSmallOverlapRepeatsNothingElse() async throws {
        try await waitForKeyframes()
        try #require(model.keyframes.count >= 3)
        let cut = model.keyframes[2] + 0.3
        let segments = [Segment(start: 0, end: cut + 0.02, colorIndex: 0),
                        Segment(start: cut, end: model.duration, colorIndex: 1)]
        let ranges = model.merge(segments, cutMode: .keyframe).ranges
        try #require(ranges.count == 2)
        #expect(isApproximately(ranges[1].start.seconds, cut, tolerance: 0.001))
    }

    /// Tries all sets of three segments between a few times, on and off keyframes. Each moment has
    /// to play as often as marked. Only what a keyframe cut adds may play too, and only once.
    @Test func mergedKeyframeCutsPlayEachMomentAsOftenAsMarked() async throws {
        try await waitForKeyframes()
        try #require(model.keyframes.count == 4)
        let times = [0, 0.2, 0.5, 0.7, 0.9, 1.2, 1.8]
        var all: [Segment] = []
        for (i, start) in times.enumerated() {
            for end in times[(i + 1)...] { all.append(Segment(start: start, end: end, colorIndex: 0)) }
        }
        let moments = stride(from: 0.05, to: 1.8, by: 0.1).map { CMTime(seconds: $0, preferredTimescale: 600) }
        var wrongCount = 0
        var firstWrong: String?
        for a in all {
            for b in all where b.start >= a.start {
                for c in all where c.start >= b.start {
                    let segments = [a, b, c]
                    let ranges = model.merge(segments, cutMode: .keyframe).ranges
                    let isRight = moments.allSatisfy { moment in
                        let marked = segments.filter { $0.start <= moment.seconds && moment.seconds < $0.end }.count
                        let played = ranges.filter { $0.containsTime(moment) }.count
                        return played == marked || (marked == 0 && played == 1)
                    }
                    if !isRight {
                        wrongCount += 1
                        firstWrong = firstWrong ?? segments.map { "\($0.start)–\($0.end)" }.joined(separator: ", ")
                    }
                }
            }
        }
        #expect(wrongCount == 0, "such as \(firstWrong ?? "")")
    }

    // MARK: Fractional frame rates

    @Test func fractionalFrameRatesUseExactTimes() async throws {
        let frameDuration = CMTime(value: 1001, timescale: 24_000)
        let url = try await TestVideo.make(seconds: 3, keyframeInterval: 15, frameDuration: frameDuration)
        let folder = try TestVideo.makeTemporaryFolder()
        defer {
            try? FileManager.default.removeItem(at: url)
            try? FileManager.default.removeItem(at: folder)
        }
        await model.load(url)
        try await waitForKeyframes()

        // Stepping lands exactly on each frame, never just before it.
        for frame in 0..<60 {
            #expect(model.mediaTime(Double(frame) / model.frameRate)
                    == CMTimeMultiply(frameDuration, multiplier: Int32(frame)))
        }

        // A keyframe cut starts on the keyframe, with no hidden frames before it.
        try #require(model.keyframes.count >= 3)
        for i in 1..<model.keyframes.count {
            let segment = Segment(start: model.keyframes[i], end: model.duration, colorIndex: 0)
            let range = model.exportRange(for: segment, cutMode: .keyframe)
            #expect(range.start == model.keyframeTimes[i])

            let output = folder.appendingPathComponent("\(i).mov")
            try await Exporter.export(asset: AVURLAsset(url: url), timeRange: range, to: output, fileType: .mov) { _ in }
            let track = try #require(try await AVURLAsset(url: output).loadTracks(withMediaType: .video).first)
            let edit = try #require(try await track.load(.segments).first)
            #expect(edit.timeMapping.source.start == .zero, "hidden pre-roll: \(edit.timeMapping.source.start.seconds)")
        }
    }

    /// The delay isn't on the track's own time grid.
    private let delay = CMTime(value: 40, timescale: 600)
    private let delayedFrame = CMTime(value: 512, timescale: 12_800)

    /// Writes a video whose edit list starts it after `delay`.
    private func makeDelayedVideo() async throws -> URL {
        let url = try await TestVideo.make(seconds: 2, keyframeInterval: 15, frameDuration: delayedFrame)
        // Rewrite the header in place. An exported composition would align the delay to the track.
        let movie = AVMutableMovie(url: url)
        let track = try #require(try await movie.loadTracks(withMediaType: .video).first)
        track.insertEmptyTimeRange(CMTimeRange(start: .zero, duration: delay))
        try movie.writeHeader(to: url, fileType: .mov, options: .addMovieHeaderToDestination)
        return url
    }

    @Test func framesOffTheTrackTimeGridKeepTheirExactTime() async throws {
        let url = try await makeDelayedVideo()
        defer { try? FileManager.default.removeItem(at: url) }
        await model.load(url)
        model.seek(to: delay.seconds)
        for i in 0..<49 {
            #expect(model.playerTime == delay + CMTimeMultiply(delayedFrame, multiplier: Int32(i)))
            expectReturningToTheSameFrame()
            model.stepFrame(1)
        }
        #expect(beepCount == 0)
    }

    /// Slowed down and sped up from 2 s, to lengths in units of 1/600 s. Not every length works here:
    /// at 701, `AVAssetImageGenerator` never returns frame 30, not even for the middle of it.
    @Test(arguments: [1901, 997, 800])
    func framesOfAVideoWithChangedSpeedAreShownAtTheirTime(length: Int64) async throws {
        let url = try await TestVideo.make(seconds: 2, frameDuration: delayedFrame)
        defer { try? FileManager.default.removeItem(at: url) }
        var grays: [Int] = []
        for i in 0..<49 {
            grays.append(try await TestVideo.grayLevel(of: url, at: CMTimeMultiply(delayedFrame, multiplier: Int32(i))))
        }
        let movie = AVMutableMovie(url: url)
        let track = try #require(try await movie.loadTracks(withMediaType: .video).first)
        track.scaleTimeRange(try await track.load(.timeRange), toDuration: CMTime(value: length, timescale: 600))
        try movie.writeHeader(to: url, fileType: .mov, options: .addMovieHeaderToDestination)

        await model.load(url)
        try #require(isApproximately(model.duration, Double(length) / 600))
        try await waitForKeyframes()
        // Keyframe cuts start at these times.
        try #require(model.keyframeTimes.count >= 4)
        for (i, time) in model.keyframeTimes.enumerated() where i * 15 < grays.count {
            #expect(try await TestVideo.grayLevel(of: url, at: time) == grays[i * 15], "keyframe \(i)")
        }
        for (i, gray) in grays.enumerated() {
            expectReturningToTheSameFrame()
            #expect(try await TestVideo.grayLevel(of: url, at: model.playerTime) == gray, "frame \(i)")
            model.stepFrame(1)
        }
        #expect(beepCount == 0)
    }

    /// Sets the cut start at the current frame and goes back to it.
    private func expectReturningToTheSameFrame() {
        let shown = model.playerTime
        model.setStart()
        model.jumpToSelectedEdge(start: true)
        #expect(model.playerTime == shown)
    }

    // MARK: Snapshots

    @Test(arguments: [("png", UTType.png), ("jpg", .jpeg)])
    func snapshotsAreSavedInTheChosenFormat(pathExtension: String, type: UTType) async throws {
        let folder = try TestVideo.makeTemporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let output = folder.appendingPathComponent("frame").appendingPathExtension(pathExtension)
        await model.saveSnapshot(of: try #require(model.asset), at: .zero, to: output).value

        #expect(model.errorMessage == nil)
        let image = try #require(CGImageSourceCreateWithURL(output as CFURL, nil))
        #expect(CGImageSourceGetType(image) as String? == type.identifier)
        #expect(CGImageSourceCreateImageAtIndex(image, 0, nil)?.width == 64)
    }

    /// The panel would show a colon as it is, but saves a slash as one.
    @Test func snapshotsAreNamedAsInTheFinder() {
        let name = EditorModel.snapshotName(for: URL(fileURLWithPath: "/10:12 clip.mov"), at: CMTime(value: 1, timescale: 1))
        #expect(name == "10/12 clip-00.00.01.000.png")
    }

    /// Opens a video in which the system can't decode the frames just before a keyframe on their own: like those from
    /// x265, it doesn't say what kind of keyframe comes after them. Returns when its frames start, and which of them
    /// are concerned.
    private func openVideoWithHiddenKeyframeKinds(withDisabledTrack: Bool = false, in folder: URL)
        async throws -> (url: URL, times: [CMTime], leading: [Int]) {
        // At a variable frame rate.
        let times: [Int64] = (0..<30).flatMap { [$0 * 32, $0 * 32 + 8] }
        let video = try await TestVideo.make(seconds: 2, frameTimes: times, withOpenGOPs: true, codec: .hevc)
        defer { try? FileManager.default.removeItem(at: video) }
        let url = folder.appendingPathComponent("video.mov")
        if withDisabledTrack {
            try await TestVideo.combine([(video, .video), (source, .video)], to: url) { i, track in
                track.isEnabled = i == 0
            }
        } else {
            try FileManager.default.copyItem(at: video, to: url)
        }
        try TestVideo.hideKeyframeKinds(in: url)
        try #require(await model.load(url))
        let starts = times.prefix(45).map { CMTime(value: $0, timescale: 600) }
        var leading: [Int] = []
        for (i, time) in starts.enumerated() where (try? await TestVideo.grayLevel(of: url, at: time)) == nil {
            leading.append(i)
        }
        try #require(!leading.isEmpty, "The video has no such frames")
        return (url, starts, leading)
    }

    @Test(arguments: [false, true])
    func snapshotsJustBeforeAKeyframeOfAnOpenGOPShowTheirFrame(withDisabledTrack: Bool) async throws {
        let folder = try TestVideo.makeTemporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let video = try await openVideoWithHiddenKeyframeKinds(withDisabledTrack: withDisabledTrack, in: folder)
        let asset = try #require(model.asset)

        for (i, start) in video.times.enumerated().dropLast() {
            // Playback can also be paused right before the next frame.
            let end = video.times[i + 1] - CMTime(value: 1, timescale: 2000)
            for time in [start, end] {
                let output = folder.appendingPathComponent("frame.png")
                await model.saveSnapshot(of: asset, at: time, to: output).value
                try #require(model.errorMessage == nil, "\(i)")
                let image = try #require(NSBitmapImageRep(data: Data(contentsOf: output)))
                #expect(image.pixelsWide == 64 && image.pixelsHigh == 64)
                // Each frame is lighter than the one before.
                let level = (try #require(image.colorAt(x: 32, y: 32)).redComponent * 255).rounded()
                #expect(abs(level - Double(i * 4)) < 2, "\(i) at \(time.seconds): \(level)")
            }
        }
    }

    /// Rather than another frame.
    @Test func aSnapshotOfADamagedFrameBeforeAKeyframeFails() async throws {
        let folder = try TestVideo.makeTemporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let video = try await openVideoWithHiddenKeyframeKinds(in: folder)
        let damaged = try #require(video.leading.last)
        let time = video.times[damaged]
        try await TestVideo.damage(video.url, time.seconds + 0.009..<time.seconds + 0.011, with: 0xFF)
        try #require(await model.load(video.url))

        let output = folder.appendingPathComponent("frame.png")
        await model.saveSnapshot(of: try #require(model.asset), at: time, to: output).value
        #expect(model.errorMessage != nil)
        #expect(!FileManager.default.fileExists(atPath: output.path))
    }

    /// The panel for the name may still be open then.
    @Test func aSnapshotStaysThatOfItsVideoWhenAnotherOneIsOpened() async throws {
        let folder = try TestVideo.makeTemporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let video = try await openVideoWithHiddenKeyframeKinds(in: folder)
        let asset = try #require(model.asset)
        let frame = model.snapshotFrame(at: video.times[video.leading[0]])
        try #require(await model.load(source))

        let output = folder.appendingPathComponent("frame.png")
        await model.saveSnapshot(of: asset, frame, to: output).value
        #expect(model.errorMessage == nil)
        #expect(FileManager.default.fileExists(atPath: output.path))
    }

    @Test func aSnapshotThatCannotBeSavedIsReported() async throws {
        let output = URL(fileURLWithPath: "/missing-\(UUID().uuidString)/frame.png")
        await model.saveSnapshot(of: try #require(model.asset), at: .zero, to: output).value
        #expect(model.errorMessage != nil)
    }

    /// Such as one on a network volume that lost its connection.
    @Test func savingASnapshotToAFolderThatDoesNotRespondDoesNotFreezeTheApp() async throws {
        let asset = try #require(model.asset)
        let volume = StuckVolume()
        defer { volume.release() }
        model.writeSnapshot = { _, _ in volume.block() }
        model.saveSnapshot(of: asset, at: .zero, to: URL(fileURLWithPath: "/frame.png"))
        try await wait(for: "write") { volume.wasAsked }
        #expect(!volume.hasAnswered)
    }

    /// Otherwise the older one could finish last and replace the newer one.
    @Test func snapshotsInTheSameFileAreSavedInOrder() async throws {
        let asset = try #require(model.asset)
        let volume = StuckVolume()
        defer { volume.release() }
        let (writes, write) = AsyncStream.makeStream(of: (file: String, isAfterFirst: Bool).self)
        model.writeSnapshot = { _, output in
            if volume.wasAsked {
                write.yield((output.lastPathComponent, volume.hasAnswered))
            } else {
                volume.block()
            }
        }
        func save(_ name: String) {
            model.saveSnapshot(of: asset, at: .zero, to: URL(fileURLWithPath: "/\(name)"))
        }
        save("same.png")
        try await wait(for: "first write") { volume.wasAsked }
        save("same.png")
        // Time for the second one to overtake the first.
        try await Task.sleep(nanoseconds: 300_000_000)
        save("other.png")

        // Only the same file has to wait.
        var iterator = writes.makeAsyncIterator()
        let other = await iterator.next()
        #expect(other?.file == "other.png" && other?.isAfterFirst == false)
        volume.release()
        let same = await iterator.next()
        #expect(same?.file == "same.png" && same?.isAfterFirst == true)
    }

    /// One that can't be read doesn't wait for those before it, but the next one still has to.
    @Test func aFailedSnapshotDoesNotLetTheNextOneOvertake() async throws {
        let asset = try #require(model.asset)
        let volume = StuckVolume()
        defer { volume.release() }
        let (writes, write) = AsyncStream.makeStream(of: Bool.self)
        model.writeSnapshot = { _, _ in
            if volume.wasAsked { write.yield(volume.hasAnswered) } else { volume.block() }
        }
        let output = URL(fileURLWithPath: "/same.png")
        model.saveSnapshot(of: asset, at: .zero, to: output)
        try await wait(for: "first write") { volume.wasAsked }
        model.saveSnapshot(of: AVURLAsset(url: URL(fileURLWithPath: "/missing.mov")), at: .zero, to: output)
        try await wait(for: "the error") { model.errorMessage != nil }
        model.saveSnapshot(of: asset, at: .zero, to: output)
        // Time to overtake the first.
        try await Task.sleep(for: .milliseconds(300))
        volume.release()
        var iterator = writes.makeAsyncIterator()
        #expect(await iterator.next() == true)
    }

    /// Only the first keyframe can be decoded on its own, and the others don't say so. Without the first part of the video,
    /// some frames can't be read, which has to be reported rather than tried forever.
    @Test(.timeLimit(.minutes(1)), arguments: [false, true])
    func snapshotsOfH264VideosWithOpenGOPsShowTheirFrame(isTrimmed: Bool) async throws {
        let folder = try TestVideo.makeTemporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = try TestVideo.makeWithOpenKeyframes(in: folder)
        let movie = AVMutableMovie(url: url)
        if isTrimmed { movie.removeTimeRange(CMTimeRange(start: .zero, end: CMTime(value: 1, timescale: 2))) }
        let edited = folder.appendingPathComponent("edited.mov")
        try FileManager.default.copyItem(at: url, to: edited)
        try movie.writeHeader(to: edited, fileType: .mov, options: .addMovieHeaderToDestination)
        try #require(await model.load(edited))
        let asset = try #require(model.asset)
        var unreadable = 0
        for frame in 0..<(isTrimmed ? 15 : 30) {
            let time = CMTime(value: CMTimeValue(frame), timescale: 30)
            if (try? await TestVideo.grayLevel(of: edited, at: time)) == nil { unreadable += 1 }
            do {
                _ = try await SnapshotReader.image(of: asset, model.snapshotFrame(at: time))
            } catch {
                #expect(isTrimmed, "\(frame): \(error)")
            }
        }
        try #require(unreadable > 0, "The system can read all frames")
    }

    @Test func snapshotsOfFramesThatTheSystemMisreadsAreRight() async throws {
        let folder = try TestVideo.makeTemporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = try TestVideo.makeWithMisreadFrames(in: folder)
        try #require(await model.load(url))
        let asset = try #require(model.asset)
        let generator = AVAssetImageGenerator(asset: asset)
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
        /// How much the pictures differ, on average.
        func difference(_ a: CGImage, _ b: CGImage) throws -> Double {
            let (a, b) = (NSBitmapImageRep(cgImage: a), NSBitmapImageRep(cgImage: b))
            let places = (0..<16 * 16).map { ($0 % 16 * 4 + 1, $0 / 16 * 4 + 1) }
            return try places.map { x, y in
                let (one, other) = (try #require(a.colorAt(x: x, y: y)), try #require(b.colorAt(x: x, y: y)))
                return abs(one.greenComponent - other.greenComponent)
            }.reduce(0, +) / Double(places.count)
        }
        var misread = 0
        for frame in 1..<30 {
            let time = CMTime(value: CMTimeValue(frame), timescale: 30)
            let expected = try #require(try await SnapshotReader.image(of: asset, ofFrameAt: time, readingFrom: .zero))
            if try await difference(generator.image(at: time).image, expected) > 0.008 { misread += 1 }
            let image = try await SnapshotReader.image(of: asset, model.snapshotFrame(at: time))
            #expect(try difference(image, expected) < 0.002, "\(frame)")
        }
        try #require(misread > 0, "The system reads all frames")
    }

    /// Setting the size of the picture to zero would crash the app.
    @Test func snapshotsOfVideosWithoutASizeDoNotCrash() async throws {
        let folder = try TestVideo.makeTemporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = try TestVideo.makeWithOpenKeyframes(in: folder)
        try TestVideo.removeSize(of: url)
        let asset = AVURLAsset(url: url)
        let track = try #require(try await asset.loadTracks(withMediaType: .video).first)
        try #require(try await track.load(.naturalSize) == .zero)
        #expect(try await SnapshotReader.image(of: asset, ofFrameAt: CMTime(value: 15, timescale: 30), readingFrom: .zero) == nil)
    }

    /// As in the other frames of the video: upright, only the first track, and with all its shades. Also if reading takes
    /// long, as from a slow disk.
    @Test(arguments: [Duration.seconds(3), .zero])
    func snapshotsJustBeforeAKeyframeLookLikeTheOthers(patience: Duration) async throws {
        let folder = try TestVideo.makeTemporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let times: [Int64] = (0..<60).map { $0 * 20 }
        let deep = try await TestVideo.make(seconds: 2, frameTimes: times, withOpenGOPs: true, codec: .hevc,
                                            profile: kVTProfileLevel_HEVC_Main10_AutoLevel as String, width: 128)
        defer { try? FileManager.default.removeItem(at: deep) }
        let url = folder.appendingPathComponent("two.mov")
        try await TestVideo.combine([(deep, .video), (source, .video)], to: url) { i, track in
            track.isEnabled = true
            track.preferredTransform = i == 0
                ? CGAffineTransform(rotationAngle: .pi / 2).concatenating(CGAffineTransform(translationX: 64, y: 0))
                // Would make the picture larger.
                : CGAffineTransform(scaleX: 3, y: 3)
        }
        try TestVideo.hideKeyframeKinds(in: url)
        try #require(await model.load(url))
        let asset = try #require(model.asset)
        var failed = 0
        for time in times.prefix(45).map({ CMTime(value: $0, timescale: 600) }) {
            if (try? await TestVideo.grayLevel(of: url, at: time)) == nil { failed += 1 }
            let image = try await SnapshotReader.image(of: asset, model.snapshotFrame(at: time), patience: patience)
            #expect(image.width == 64 && image.height == 128 && image.bitsPerComponent == 16, "\(time.seconds): \(image)")
            // The last frames are light, so a part without the picture would be seen.
            if time.seconds > 1 {
                let bitmap = NSBitmapImageRep(cgImage: image)
                for y in [4, 124] { #expect(try #require(bitmap.colorAt(x: 32, y: y)).redComponent > 0.3, "\(time.seconds), \(y)") }
            }
        }
        try #require(failed > 0, "The video has no such frames")
    }

    /// The system leaves it out of the size.
    @Test func snapshotsOfStreamsKeepTheShapeOfTheirPixels() async throws {
        let folder = try TestVideo.makeTemporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        try #require(await model.load(try TestVideo.makeTransportStreamWithWidePixels(in: folder)))
        let asset = try #require(model.asset)
        let first = try #require(model.snapshotFrame(at: .zero).start)
        let frame = model.snapshotFrame(at: CMTime(seconds: model.duration / 2, preferredTimescale: 600))
        let time = try #require(frame.start)
        try #require(time > first)
        let usual = try await SnapshotReader.image(of: asset, frame)
        let image = try #require(try await SnapshotReader.image(of: asset, ofFrameAt: time, readingFrom: first))
        try #require(usual.width != usual.height)
        #expect(image.width == usual.width && image.height == usual.height)
        // All of the picture is there, rather than a part of it or black next to it.
        let (bitmap, expected) = (NSBitmapImageRep(cgImage: image), NSBitmapImageRep(cgImage: usual))
        for x in [1, usual.width / 2, usual.width - 2] {
            let (shown, wanted) = (try #require(bitmap.colorAt(x: x, y: 4)), try #require(expected.colorAt(x: x, y: 4)))
            #expect(abs(shown.redComponent - wanted.redComponent) < 0.1, "\(x)")
        }
    }

    @Test func snapshotsAfterTheLastFrameShowThatFrame() async throws {
        let folder = try TestVideo.makeTemporaryFolder()
        let short = try await TestVideo.make(seconds: 0.4)
        defer {
            try? FileManager.default.removeItem(at: folder)
            try? FileManager.default.removeItem(at: short)
        }
        let audio = folder.appendingPathComponent("audio.wav")
        try TestVideo.writeSilence(to: audio)
        let url = folder.appendingPathComponent("long-audio.mov")
        try await TestVideo.combine([(short, .video), (audio, .audio)], to: url) { _, _ in }
        await model.load(url)
        try #require(model.duration > 0.9)
        let lastFrame = try await TestVideo.grayLevel(of: url, at: CMTime(value: 11, timescale: 30))

        for time in [0.4, 0.7, model.duration] {
            model.seek(to: time)
            #expect(try await TestVideo.grayLevel(of: url, at: model.snapshotTime) == lastFrame, "\(time)")
        }
        // Where there are frames, it's the one on screen.
        model.seek(to: 0.2)
        #expect(model.snapshotTime == model.playerTime)
    }

    @Test func snapshotsBeforeTheFirstFrameShowThatFrame() async throws {
        let url = try await makeDelayedVideo()
        defer { try? FileManager.default.removeItem(at: url) }
        await model.load(url)
        #expect(model.snapshotTime == delay)
        _ = try await TestVideo.grayLevel(of: url, at: model.snapshotTime)
    }

    @Test func keyframesOffTheTrackTimeGridKeepTheirExactTime() async throws {
        let url = try await makeDelayedVideo()
        defer { try? FileManager.default.removeItem(at: url) }

        await model.load(url)
        try await waitForKeyframes()
        try #require(model.keyframeTimes.count >= 3)
        try #require(model.keyframeTimes[0] == delay)

        for (seconds, exact) in zip(model.keyframes, model.keyframeTimes) {
            #expect(model.mediaTime(seconds) == exact)
            let segment = Segment(start: seconds, end: model.duration, colorIndex: 0)
            #expect(model.exportRange(for: segment, cutMode: .precise).start == exact)
        }
    }

    @Test func audioFilesAreRefusedAndTheOpenVideoStays() async throws {
        let audio = FileManager.default.temporaryDirectory.appendingPathComponent("kerf-audio-\(UUID()).wav")
        defer { try? FileManager.default.removeItem(at: audio) }
        try TestVideo.writeSilence(to: audio)
        try #require(try await AVURLAsset(url: audio).load(.isPlayable))

        await model.load(audio)
        #expect(model.errorMessage?.contains(audio.lastPathComponent) == true)
        #expect(model.url == source)
    }

    // MARK: Finding keyframes

    @Test func aFailedKeyframeScanIsReported() async throws {
        try await waitForKeyframes()
        #expect(!model.areKeyframesUnavailable)

        model.scanForKeyframes = { _, _ in throw CocoaError(.fileReadCorruptFile) }
        await model.load(source)
        #expect(!model.areKeyframesUnavailable, "Still scanning")
        try await waitForKeyframes()
        #expect(model.areKeyframesUnavailable)
        #expect(!model.isVideoIncomplete)
        #expect(model.errorMessage == nil)
    }

    /// Going back to a keyframe before the missing part would make the export fail.
    @Test func keyframeCutsDoNotGoBackOverAMissingPart() async throws {
        let keyframes = [0, 0.5, 1.5].map { CMTime(seconds: $0, preferredTimescale: 600) }
        model.scanForKeyframes = { _, _ in
            throw KeyframeScanner.IncompleteVideo(missing: [range(0.7, 0.9), range(1, 1.5)],
                                                  found: .init(keyframes: keyframes))
        }
        await model.load(source)
        try await waitForKeyframes()
        #expect(model.keyframes == [0, 0.5, 1.5])
        func start(_ marked: Double) -> Double {
            model.exportRange(for: Segment(start: marked, end: 2, colorIndex: 0), cutMode: .keyframe).start.seconds
        }
        #expect(start(0.6) == 0.5)
        #expect(isApproximately(start(0.95), 0.95, tolerance: 0.001))
        #expect(start(1.5) == 1.5, "The keyframe that the missing part ends at")
        #expect(start(1.8) == 1.5)

        model.segments = [Segment(start: 0.6, end: 0.7, colorIndex: 0)]
        #expect(!model.hasSegmentsWithoutKeyframe)
        model.segments.append(Segment(start: 0.95, end: 1, colorIndex: 1))
        #expect(model.hasSegmentsWithoutKeyframe)
    }

    @Test func missingFramesAreNoticedOnOpening() async throws {
        let folder = try TestVideo.makeTemporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let video = try await TestVideo.exportWithHeaderFirst(AVURLAsset(url: source), in: folder)
        await model.load(video)
        try await waitForKeyframes()
        #expect(!model.isVideoIncomplete)
        #expect(model.missingRanges.isEmpty)

        try TestVideo.keepFrames(0.6, of: video)
        await model.load(video)
        try await waitForKeyframes()
        #expect(model.isVideoIncomplete)
        #expect(!model.areKeyframesUnavailable)
        #expect(model.keyframes.count >= 2)
        #expect(model.canExport, "The rest can still be exported")
        #expect(model.missingRanges.count == 1)
        let missing = try #require(model.missingRanges.first)
        #expect(missing.lowerBound > 0.5 && missing.lowerBound < 1.9)
        #expect(isApproximately(missing.upperBound, model.duration, tolerance: 0.05))

        await model.load(source)
        #expect(!model.isVideoIncomplete)
        #expect(model.missingRanges.isEmpty)
    }

    @Test func damagedFramesAreNoticedOnOpening() async throws {
        let folder = try TestVideo.makeTemporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let video = folder.appendingPathComponent("damaged.mov")
        try FileManager.default.copyItem(at: source, to: video)
        try await TestVideo.damage(video, 0.5..<1)
        await model.load(video)
        try await waitForKeyframes()
        #expect(model.damagedRanges.count == 1)
        let damaged = try #require(model.damagedRanges.first)
        #expect(isApproximately(damaged.lowerBound, 0.5) && isApproximately(damaged.upperBound, 1))
        #expect(!model.isVideoIncomplete, "All of it can be exported")
        #expect(!model.areKeyframesUnavailable)
        #expect(model.canExport)

        await model.load(source)
        #expect(model.damagedRanges.isEmpty)
        try await waitForKeyframes()
        #expect(model.damagedRanges.isEmpty)
    }

    @Test func missingSoundIsNoticedOnOpening() async throws {
        let folder = try TestVideo.makeTemporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let original = try await TestVideo.makeWithSound(seconds: 4, compressed: true, in: folder)
        let video = try await TestVideo.exportWithHeaderFirst(AVURLAsset(url: original), in: folder)
        await model.load(video)
        try await waitForKeyframes()
        #expect(!model.isVideoIncomplete)
        let keyframes = model.keyframes

        try TestVideo.moveFramesPastTheEnd(of: video, track: 1) { $0 / 2 }
        await model.load(video)
        try await waitForKeyframes()
        #expect(model.isVideoIncomplete)
        #expect(model.missingRanges.count == 1)
        #expect(model.keyframes == keyframes)
    }

    /// Opens a precise cut of the video, which hides the frames before its start.
    private func loadPreciseCut(_ timeRange: CMTimeRange) async throws {
        let folder = try TestVideo.makeTemporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let output = folder.appendingPathComponent("cut.mov")
        try await Exporter.export(asset: AVURLAsset(url: source), timeRange: timeRange,
                                  to: output, fileType: .mov) { _ in }
        await model.load(output)
        try await waitForKeyframes()
    }

    /// Between two keyframes, there's nothing wrong with finding none.
    @Test func aCutWithoutKeyframesIsNotAFailedScan() async throws {
        try await loadPreciseCut(range(0.6, 0.9))
        try #require(model.keyframes.isEmpty)
        #expect(!model.areKeyframesUnavailable)
        #expect(model.hasSegmentsWithoutKeyframe)
    }

    @Test func segmentsBeforeTheFirstKeyframeAreNoticed() async throws {
        try await waitForKeyframes()
        #expect(!model.hasSegmentsWithoutKeyframe)

        try await loadPreciseCut(range(0.7, 1.9))
        let first = try #require(model.keyframes.first)
        try #require(first > 0.2)
        #expect(model.hasSegmentsWithoutKeyframe)
        #expect(model.exportRange(for: model.segments[0], cutMode: .keyframe).start == .zero)

        model.segments = [Segment(start: first, end: model.duration, colorIndex: 0)]
        #expect(!model.hasSegmentsWithoutKeyframe)
        // Segments that aren't exported don't count.
        var disabled = Segment(start: 0, end: first, colorIndex: 1)
        disabled.isEnabled = false
        model.segments.append(disabled)
        #expect(!model.hasSegmentsWithoutKeyframe)
    }

    /// The first frame is a keyframe, but the video starts before it.
    @Test func aLateFirstFrameNeedsNoKeyframeBeforeIt() async throws {
        let url = try await makeDelayedVideo()
        defer { try? FileManager.default.removeItem(at: url) }
        await model.load(url)
        try await waitForKeyframes()
        try #require(model.segments[0].start == 0)
        #expect(!model.hasSegmentsWithoutKeyframe)
    }

    /// The disabled first track has a different frame rate and keyframes.
    @Test func keyframesComeFromTheEnabledVideoTrack() async throws {
        let hidden = try await TestVideo.make(seconds: 2, keyframeInterval: 5, frameDuration: CMTime(value: 1, timescale: 10))
        let folder = try TestVideo.makeTemporaryFolder()
        defer {
            try? FileManager.default.removeItem(at: hidden)
            try? FileManager.default.removeItem(at: folder)
        }
        try await waitForKeyframes()
        let expected = model.keyframes

        let output = folder.appendingPathComponent("two-tracks.mov")
        try await TestVideo.combine([(hidden, .video), (source, .video)], to: output) { i, track in
            track.isEnabled = i == 1
        }
        let exported = AVURLAsset(url: output)
        let first = try #require(try await exported.loadTracks(withMediaType: .video).first)
        try #require(try await !first.load(.isEnabled))

        await model.load(output)
        try await waitForKeyframes()
        #expect(isApproximately(model.frameRate, 30, tolerance: 0.5))
        #expect(model.keyframes.count == expected.count)
        #expect(zip(model.keyframes, expected).allSatisfy { isApproximately($0, $1, tolerance: 0.002) })
    }

    // MARK: Videos that stop playing

    /// The player doesn't report this itself.
    @Test(arguments: [false, true])
    func disconnectingTheDiskOfTheVideoIsReported(isLink: Bool) async throws {
        let folder = try TestVideo.makeTemporaryFolder()
        let (volume, other) = (folder.appendingPathComponent("volume"), folder.appendingPathComponent("other"))
        defer {
            for url in [volume, other] where FileManager.default.fileExists(atPath: url.path) {
                try? hdiutil("detach", url.path, "-force")
            }
            try? FileManager.default.removeItem(at: folder)
        }
        // Not on the main thread, which other tests need.
        try await BlockingIO.runToEnd {
            for url in [volume, other] {
                let disk = try makeDisk(url.lastPathComponent, in: folder)
                try hdiutil("attach", disk.path, "-nobrowse", "-mountpoint", url.path)
            }
        }
        var video = volume.appendingPathComponent("holiday.mov")
        try FileManager.default.copyItem(at: source, to: video)
        if isLink {
            let link = folder.appendingPathComponent("holiday.mov")
            try FileManager.default.createSymbolicLink(at: link, withDestinationURL: video)
            video = link
        }
        try #require(await model.load(video))
        try await waitForPlayer()

        var unmounted: [String] = []
        let observation = NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didUnmountNotification)
            .compactMap { ($0.userInfo?[NSWorkspace.volumeURLUserInfoKey] as? URL)?.lastPathComponent }
            .sink { unmounted.append($0) }
        defer { observation.cancel() }
        try await BlockingIO.runToEnd { try hdiutil("detach", other.path, "-force") }
        try await wait(for: "the other disk") { unmounted.contains("other") }
        #expect(model.errorMessage == nil)

        model.player.play()
        try await BlockingIO.runToEnd { try hdiutil("detach", volume.path, "-force") }
        try await wait(for: "the message") { model.errorMessage != nil }
        #expect(model.errorMessage?.contains("holiday.mov") == true)
        #expect(model.player.timeControlStatus == .paused)
        // The segments are still there to look at.
        #expect(model.segments.count == 1)

        // Its time would go on without a picture.
        model.dismissError()
        model.togglePlay()
        #expect(model.errorMessage != nil)
        #expect(model.player.timeControlStatus == .paused)

        model.dismissError()
        try #require(await model.load(source))
        try await waitForPlayer()
        model.togglePlay()
        #expect(model.errorMessage == nil)
        #expect(model.player.timeControlStatus != .paused)
    }

    /// The system refuses to open it while anything of the old one is still in use.
    /// The segments may not fit anymore if the file was changed meanwhile.
    @Test(arguments: [false, true])
    func aVideoCanBeOpenedAgainOnceItsDiskIsBack(isChanged: Bool) async throws {
        let folder = try TestVideo.makeTemporaryFolder()
        let volume = folder.appendingPathComponent("volume")
        defer {
            if FileManager.default.fileExists(atPath: volume.path) { try? hdiutil("detach", volume.path, "-force") }
            try? FileManager.default.removeItem(at: folder)
        }
        let disk = try await BlockingIO.runToEnd {
            let disk = try makeDisk("disk", in: folder)
            try hdiutil("attach", disk.path, "-nobrowse", "-mountpoint", volume.path)
            return disk
        }
        let video = volume.appendingPathComponent("holiday.mov")
        try FileManager.default.copyItem(at: source, to: video)
        // The view uses the video too.
        let (window, _) = makeWindow(showing: PlayerView().environmentObject(model), width: 300, height: 200)
        window.orderFront(nil)
        defer { window.close() }
        // As if the disk had been disconnected before the scan was done.
        model.scanForKeyframes = { @Sendable asset, track in
            var result = try await KeyframeScanner.scan(asset: asset, track: track)
            result.keyframes = Array(result.keyframes.prefix(1))
            return result
        }
        try #require(await model.load(video))
        try await waitForPlayer()
        try await waitForKeyframes()
        #expect(model.keyframeTimes.count == 1)
        model.scanForKeyframes = KeyframeScanner.scan
        model.seek(to: 1)
        model.splitSelectedSegment()
        model.isExportSheetPresented = true

        try await BlockingIO.runToEnd { try hdiutil("detach", volume.path, "-force") }
        try await wait(for: "the message") { model.errorMessage != nil }
        // Long enough for the player to report its time.
        try await Task.sleep(for: .milliseconds(200))
        #expect(model.hasVideo)
        #expect(!model.isExportSheetPresented)
        #expect(model.currentTime == 1)
        #expect(model.playerTime.seconds == 1)
        #expect(model.segments.count == 2)
        let actions: [() -> Void] = [model.togglePlay, model.presentExportSheet, model.saveSnapshot,
                                     { [model] in model.stepFrame(1) }]
        for action in actions {
            model.dismissError()
            action()
            #expect(model.errorMessage?.contains("holiday.mov") == true)
            #expect(!model.isExportSheetPresented)
        }
        model.dismissError()
        model.seek(to: 0.5)
        #expect(model.currentTime == 0.5)

        try await BlockingIO.runToEnd {
            try hdiutil("attach", disk.path, "-nobrowse", "-mountpoint", volume.path)
        }
        if isChanged {
            try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -1000)],
                                                  ofItemAtPath: video.path)
        }
        let folderForExports = URL(fileURLWithPath: "/exports")
        model.chosenExportFolder = folderForExports
        let (segments, selection) = (model.segments, model.selectedSegmentID)
        var questionCount = 0
        model.confirmDiscardingSegments = { _ in
            questionCount += 1
            return true
        }
        #expect(await model.load(video))
        #expect(model.errorMessage == nil)
        if isChanged {
            #expect(questionCount == 1)
            #expect(model.segments.count == 1)
            #expect(!model.hasSegmentsToLose)
            #expect(model.chosenExportFolder == nil)
        } else {
            #expect(questionCount == 0)
            #expect(model.segments == segments)
            #expect(model.selectedSegmentID == selection)
            // They weren't exported, so they can still be lost.
            #expect(model.hasSegmentsToLose)
            #expect(model.chosenExportFolder == folderForExports)
        }
        try await waitForKeyframes()
        #expect(model.keyframeTimes.count > 1)
        let time = isChanged ? 0 : 0.5
        try await waitForPlayer()
        try await wait(for: "the frame") { model.player.currentTime().seconds == time }
        #expect(model.currentTime == time)

        model.togglePlay()
        #expect(model.player.timeControlStatus != .paused)
        try await wait(for: "playback") { model.currentTime > time + 0.1 }

        // The question is only skipped after a disconnection.
        if !isChanged {
            #expect(await model.load(video))
            #expect(questionCount == 1)
            #expect(model.segments.count == 1)
        }
    }

    /// Even one with the same name and folders.
    @Test func nothingIsExportedToADiskInPlaceOfTheChosenOne() async throws {
        let disks = try await BlockingIO.runToEnd { try SwappableDisks() }
        defer { disks.remove() }
        let exports = disks.exports
        func attach(_ disk: URL) async throws { try await BlockingIO.runToEnd { try disks.attach(disk) } }
        try #require(await model.load(source))
        try await attach(disks.chosen)
        model.chosenExportFolder = exports
        #expect(await model.exportDisk?.value != nil)

        try await attach(disks.other)
        // The disk of the video can still be renamed then, which doesn't change what was chosen.
        model.volumeChanged(from: exports.deletingLastPathComponent(), to: nil)
        model.volumeChanged(from: URL(fileURLWithPath: "/Volumes/a"), to: URL(fileURLWithPath: "/Volumes/b"))
        try await Task.sleep(for: .milliseconds(200))
        startExport(of: model, to: exports)
        try await wait(for: "the message") { !model.isExporting }
        #expect(model.errorMessage == ExportError.folderNotFound("exports").localizedDescription)
        #expect(try disks.exportedFiles().isEmpty)
        model.dismissError()

        // The chosen one is back.
        try await attach(disks.chosen)
        startExport(of: model, to: exports)
        try await wait(for: "the export") { !model.isExporting }
        #expect(model.errorMessage == nil)
        #expect(try disks.exportedFiles().count == 1)

        // Choosing the folder on the other disk is fine.
        try await attach(disks.other)
        model.chosenExportFolder = exports
        #expect(await model.exportDisk?.value != nil)
        startExport(of: model, to: exports)
        try await wait(for: "the export") { !model.isExporting }
        #expect(model.errorMessage == nil)
        #expect(try disks.exportedFiles().count == 1)
    }

    /// Not even the remaining segments, if the disk is replaced during the export.
    @Test func theRestIsNotExportedToADiskThatTakesThePlace() async throws {
        let disks = try await BlockingIO.runToEnd { try SwappableDisks() }
        defer { disks.remove() }
        try await BlockingIO.runToEnd { try disks.attach(disks.chosen) }
        try #require(await model.load(source))
        try await waitForKeyframes()
        for time in [0.5, 1] {
            model.seek(to: time)
            model.splitSelectedSegment()
        }
        model.chosenExportFolder = disks.exports
        #expect(await model.exportDisk?.value != nil)
        let count = OSAllocatedUnfairLock(initialState: 0)
        // Called before each segment.
        model.findUniqueURL = { folder, baseName, suffix, ext in
            if count.withLock({ $0 += 1; return $0 }) == 2 { try? disks.attach(disks.other) }
            return Exporter.uniqueURL(in: folder, baseName: baseName, suffix: suffix, ext: ext)
        }

        startExport(of: model, to: disks.exports, mode: .separate)
        try await wait(for: "the export") { !model.isExporting }
        #expect(try disks.exportedFiles().isEmpty)
        let message = try #require(model.errorMessage)
        #expect(message.contains(ExportError.folderNotFound("exports").localizedDescription), "\(message)")
        try await BlockingIO.runToEnd { try disks.attach(disks.chosen) }
        #expect(try disks.exportedFiles().count == 1)
    }

    /// Such as a backup of the disk with the same name. Editing goes on, but it wasn't chosen for exports.
    @Test func theExportFolderIsNotTakenForOneOnACopyOfTheDisk() async throws {
        let disks = try await BlockingIO.runToEnd { try SwappableDisks() }
        defer { disks.remove() }
        let video = disks.exports.deletingLastPathComponent().appendingPathComponent("holiday.mov")
        func attach(_ disk: URL) async throws {
            try await BlockingIO.runToEnd { [source] in
                try disks.attach(disk)
                if !FileManager.default.fileExists(atPath: video.path) {
                    try FileManager.default.copyItem(at: source, to: video)
                    try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_577_934_245)],
                                                          ofItemAtPath: video.path)
                }
            }
        }
        try await attach(disks.chosen)
        try #require(await model.load(video))
        model.seek(to: 1)
        model.splitSelectedSegment()
        let mounted = try #require(try video.resourceValues(forKeys: [.volumeURLKey]).volume)
        let exports = mounted.appendingPathComponent("exports", isDirectory: true)
        model.chosenExportFolder = exports
        try #require(await model.exportDisk?.value != nil)

        // The other one can also be disconnected for a moment.
        for (disk, isChosen) in [(disks.other, false), (disks.other, false), (disks.chosen, true)] {
            try await attach(disk)
            try await wait(for: "the message") { model.errorMessage != nil }
            model.dismissError()
            #expect(await model.load(video))
            #expect(model.segments.count == 2)
            #expect(model.exportFolder?.path == exports.path)
            startExport(of: model, to: try #require(model.exportFolder))
            try await wait(for: "the export") { !model.isExporting }
            #expect(model.errorMessage == (isChosen ? nil : ExportError.folderNotFound("exports").localizedDescription))
            #expect(try disks.exportedFiles().count == (isChosen ? 1 : 0))
            model.dismissError()
            model.exportResult = nil
        }
    }

    /// The disk that was there before may respond only after the folder was chosen again.
    @Test func aLateResponseDoesNotHoldUpTheChosenDisk() async throws {
        let volume = StuckVolume()
        defer { volume.release() }
        model.findDisk = { _ in
            if volume.wasAsked { return "new" }
            volume.block()
            return "old"
        }
        let folder = URL(fileURLWithPath: "/Volumes/Exports", isDirectory: true)
        model.chosenExportFolder = folder
        try await wait(for: "the first disk") { volume.wasAsked }
        model.chosenExportFolder = folder
        #expect(await model.exportDisk?.value == "new")
        #expect(!volume.hasAnswered)
    }

    /// Such as one that was asleep when the folder was chosen. Another one may take its place by then.
    @Test func anExportWaitsUntilTheChosenDiskIsKnown() async throws {
        let folder = try TestVideo.makeTemporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        try #require(await model.load(source))
        let volume = StuckVolume()
        defer { volume.release() }
        model.findDisk = { _ in
            if volume.wasAsked { return "other" }
            volume.block()
            return "chosen"
        }
        model.chosenExportFolder = folder
        startExport(of: model, to: folder)
        try await Task.sleep(for: .milliseconds(200))
        #expect(model.isExporting)
        volume.release()
        try await wait(for: "the message") { !model.isExporting }
        #expect(model.errorMessage == ExportError.folderNotFound(folder.lastPathComponent).localizedDescription)
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path).isEmpty)
    }

    @Test func anExportCanBeCancelledBeforeTheChosenDiskIsKnown() async throws {
        let folder = try TestVideo.makeTemporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        try #require(await model.load(source))
        let volume = StuckVolume()
        defer { volume.release() }
        model.findDisk = { _ in volume.block(); return "chosen" }
        model.chosenExportFolder = folder
        startExport(of: model, to: folder)
        try await Task.sleep(for: .milliseconds(200))
        try await stopExport(of: model)
        #expect(!volume.hasAnswered)
        #expect(model.errorMessage == nil)
        #expect(model.exportResult == nil)
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path).isEmpty)
    }

    /// The sleeping one that was chosen, before it's known.
    @Test func theDiskCanBeRenamedWhileTheExportWaitsForIt() async throws {
        let disk = try await BlockingIO.runToEnd { try RenamableDisk() }
        defer { disk.remove() }
        try #require(await model.load(source))
        let volume = StuckVolume()
        defer { volume.release() }
        model.findDisk = { folder in
            let uuid = folder.diskUUID
            if !volume.wasAsked { volume.block() }
            return uuid
        }
        model.chosenExportFolder = disk.old
        startExport(of: model, to: disk.old)
        try await Task.sleep(for: .milliseconds(200))
        #expect(model.isExporting)
        try await BlockingIO.runToEnd { disk.rename() }
        volume.release()
        try await wait(for: "the export") { !model.isExporting }
        #expect(model.errorMessage == nil)
        #expect(model.exportResult?.files.first?.deletingLastPathComponent().path == disk.new.path)
    }

    @Test func theDiskCanBeRenamedWhileItIsCompared() async throws {
        let disk = try await BlockingIO.runToEnd { try RenamableDisk() }
        defer { disk.remove() }
        try #require(await model.load(source))
        model.chosenExportFolder = disk.old
        #expect(await model.exportDisk?.value != nil)
        model.findDisk = { folder in
            // Only the first call does.
            disk.rename()
            return folder.diskUUID
        }
        startExport(of: model, to: disk.old)
        try await wait(for: "the export") { !model.isExporting }
        #expect(model.errorMessage == nil)
        #expect(model.exportResult?.files.first?.deletingLastPathComponent().path == disk.new.path)
    }

    /// Something else may have its old place, or it was renamed meanwhile.
    @Test func editingGoesOnIfTheDiskComesBackInAnotherPlace() async throws {
        let folder = try TestVideo.makeTemporaryFolder()
        let (old, new) = (folder.appendingPathComponent("old"), folder.appendingPathComponent("new"))
        defer {
            for url in [old, new] where FileManager.default.fileExists(atPath: url.path) {
                try? hdiutil("detach", url.path, "-force")
            }
            try? FileManager.default.removeItem(at: folder)
        }
        let disk = try await BlockingIO.runToEnd {
            let disk = try makeDisk("disk", in: folder)
            try hdiutil("attach", disk.path, "-nobrowse", "-mountpoint", old.path)
            return disk
        }
        for name in ["holiday.mov", "copy.mov"] {
            try FileManager.default.copyItem(at: source, to: old.appendingPathComponent(name))
        }
        try #require(await model.load(old.appendingPathComponent("holiday.mov")))
        model.seek(to: 1)
        model.splitSelectedSegment()
        let segments = model.segments
        var unmounted: URL?
        let observation = NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didUnmountNotification)
            .compactMap { $0.userInfo?[NSWorkspace.volumeURLUserInfoKey] as? URL }
            .filter { $0.lastPathComponent == "old" }
            .sink { unmounted = $0 }
        defer { observation.cancel() }
        let mounted = try #require(try old.resourceValues(forKeys: [.volumeURLKey]).volume)
        model.chosenExportFolder = mounted.appendingPathComponent("Exports", isDirectory: true)

        try await BlockingIO.runToEnd { try hdiutil("detach", old.path, "-force") }
        try await wait(for: "the message") { model.errorMessage != nil }
        #expect(unmounted?.path == mounted.path)
        model.dismissError()
        try await BlockingIO.runToEnd { try hdiutil("attach", disk.path, "-nobrowse", "-mountpoint", new.path) }
        var questionCount = 0
        model.confirmDiscardingSegments = { _ in
            questionCount += 1
            return false
        }
        // The same size and date, but another file.
        #expect(await !model.load(new.appendingPathComponent("copy.mov")))
        #expect(questionCount == 1)

        #expect(await model.load(new.appendingPathComponent("holiday.mov")))
        #expect(questionCount == 1)
        #expect(model.segments == segments)
        #expect(model.currentTime == 1)
        #expect(model.url?.path == new.appendingPathComponent("holiday.mov").path)
        let remounted = try #require(try new.resourceValues(forKeys: [.volumeURLKey]).volume)
        #expect(model.exportFolder?.path == remounted.appendingPathComponent("Exports").path)
    }

    /// Its segments would be lost for a video that can't be played, or isn't there anymore.
    @Test(arguments: [false, true])
    func theOpenVideoStaysIfTheDiskOfTheNextOneIsGone(isRenamed: Bool) async throws {
        let folder = try TestVideo.makeTemporaryFolder()
        let volume = folder.appendingPathComponent("volume")
        defer {
            if FileManager.default.fileExists(atPath: volume.path) { try? hdiutil("detach", volume.path, "-force") }
            try? FileManager.default.removeItem(at: folder)
        }
        try await BlockingIO.runToEnd {
            try hdiutil("attach", makeDisk("disk", in: folder).path, "-nobrowse", "-mountpoint", volume.path)
        }
        let next = volume.appendingPathComponent("holiday.mov")
        try FileManager.default.copyItem(at: source, to: next)
        model.seek(to: 1)
        model.splitSelectedSegment()

        let (unmounts, unmount) = AsyncStream.makeStream(of: String.self)
        let observation = NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didUnmountNotification)
            .compactMap { ($0.userInfo?[NSWorkspace.volumeURLUserInfoKey] as? URL)?.path }
            .sink { unmount.yield($0) }
        defer { observation.cancel() }
        let mounted = try #require(try next.resourceValues(forKeys: [.volumeURLKey]).volume)
        model.confirmDiscardingSegments = { [model] _ in
            if isRenamed {
                model.volumeChanged(from: mounted, to: URL(fileURLWithPath: "/Volumes/Renamed"))
                return true
            }
            try? await BlockingIO.runToEnd { try hdiutil("detach", volume.path, "-force") }
            _ = await unmounts.first { @Sendable path in path.hasSuffix(folder.lastPathComponent + "/volume") }
            return true
        }
        #expect(await !model.load(next))
        #expect(model.errorMessage?.contains("holiday.mov") == true)
        #expect(model.url == source)
        #expect(model.segments.count == 2)
        model.togglePlay()
        #expect(model.player.timeControlStatus != .paused)
    }

    /// Its place then changes, and another disk can take the old one.
    @Test func renamingTheDiskOfTheVideoIsNoticed() async throws {
        let volume = try #require(try source.resourceValues(forKeys: [.volumeURLKey]).volume)
        let renamed = URL(fileURLWithPath: "/Volumes/Renamed-\(UUID().uuidString)", isDirectory: true)
        // Only for this model: others in the tests have their videos on the same disk.
        model.volumeChanged(from: volume, to: renamed)
        model.volumeChanged(from: volume, to: nil)
        #expect(model.errorMessage == nil)
        NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.didUnmountNotification, object: nil,
                                                   userInfo: [NSWorkspace.volumeURLUserInfoKey: renamed])
        #expect(model.errorMessage != nil)
    }

    /// The player goes on with the file, so exports have to find its new place too.
    @Test(arguments: [(ExportMode.separate, false), (.merge, true)])
    func exportsWorkAfterTheDiskIsRenamed(mode: ExportMode, choosesFolder: Bool) async throws {
        let disk = try await BlockingIO.runToEnd { try RenamableDisk() }
        defer { disk.remove() }
        let (old, new) = (disk.old, disk.new)
        // Names can be encoded in two ways. This isn't the one that file URLs are made with.
        let name = "\u{30AC}\u{30A4}\u{30C9}.mov"
        func composedURL(in folder: URL) throws -> URL {
            let escaped = try #require(name.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed))
            return try #require(URL(string: folder.absoluteString + escaped))
        }
        let video = try composedURL(in: old)
        try FileManager.default.copyItem(at: source, to: video)
        let exports = old.appendingPathComponent("exports", isDirectory: true)
        try FileManager.default.createDirectory(at: exports, withIntermediateDirectories: false)
        try #require(await model.load(video))
        try await waitForKeyframes()
        model.seek(to: 1)
        model.splitSelectedSegment()
        if choosesFolder { model.chosenExportFolder = exports }

        try await BlockingIO.runToEnd { disk.rename() }
        try await wait(for: "the new place") { model.url != video }
        let renamed = try composedURL(in: new)
        #expect(model.url?.path == renamed.path)
        #expect(model.errorMessage == nil)
        #expect(model.segments.count == 2)
        let target = choosesFolder ? new.appendingPathComponent("exports") : new
        let exportFolder = try #require(model.exportFolder)
        #expect(exportFolder.path == target.path)

        startExport(of: model, to: exportFolder, mode: mode, container: .source)
        try await wait(for: "the export") { !model.isExporting }
        #expect(model.errorMessage == nil)
        guard case .finished(let files) = model.exportResult else {
            Issue.record("\(String(describing: model.exportResult))")
            return
        }
        #expect(files.count == (mode == .separate ? 2 : 1))
        #expect(files.allSatisfy { $0.deletingLastPathComponent().path == target.path })

        // Its segments are kept there as well.
        model.moveEdge(of: model.segments[0].id, end: 0.5)
        let segments = model.segments
        try await BlockingIO.runToEnd { try hdiutil("detach", new.path, "-force") }
        try await wait(for: "the message") { model.errorMessage != nil }
        model.dismissError()
        try await BlockingIO.runToEnd { try hdiutil("attach", disk.image.path, "-nobrowse") }
        model.confirmDiscardingSegments = { _ in
            Issue.record("Asked to discard the segments")
            return false
        }
        #expect(await model.load(renamed))
        #expect(model.segments == segments)
        // It's the same disk again, so another new name is followed too.
        let last = URL(fileURLWithPath: "/Volumes/Last", isDirectory: true)
        model.volumeChanged(from: new, to: last)
        #expect(model.exportFolder?.path == (choosesFolder ? last.appendingPathComponent("exports") : last).path)
        // Not only at the end: on the main thread, the disk would wait for the video to be closed.
        try await BlockingIO.runToEnd { try hdiutil("detach", new.path, "-force") }
    }

    /// All files are found afterwards, also those saved before.
    @Test(arguments: [(ExportMode.separate, 1), (.separate, 2), (.merge, 1)])
    func theDiskCanBeRenamedDuringAnExport(mode: ExportMode, renamedInExport number: Int) async throws {
        let disk = try await BlockingIO.runToEnd { try RenamableDisk() }
        defer { disk.remove() }
        let video = disk.old.appendingPathComponent("holiday.mov")
        try FileManager.default.copyItem(at: source, to: video)
        try #require(await model.load(video))
        try await waitForKeyframes()
        model.seek(to: 1)
        model.splitSelectedSegment()
        let count = OSAllocatedUnfairLock(initialState: 0)
        model.makeWorkFolder = { url in
            let folder = try WorkFolders().make(for: url)
            if count.withLock({ $0 += 1; return $0 }) == number { disk.rename() }
            return folder
        }

        startExport(of: model, to: disk.old, mode: mode, container: .source)
        try await wait(for: "the export") { !model.isExporting }
        #expect(model.errorMessage == nil)
        guard case .finished(let files) = model.exportResult else {
            Issue.record("\(String(describing: model.exportResult))")
            return
        }
        #expect(files.count == (mode == .separate ? 2 : 1))
        #expect(files.allSatisfy { $0.deletingLastPathComponent().path == disk.new.path })
        #expect(files.allSatisfy { FileManager.default.fileExists(atPath: $0.path) })
        // Not only at the end: on the main thread, the disk would wait for the video to be closed.
        try await BlockingIO.runToEnd { disk.remove() }
    }

    /// The link is on the renamed disk, but not the file itself.
    @Test func aLinkOnARenamedDiskIsFollowed() async throws {
        let folder = try TestVideo.makeTemporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let link = folder.appendingPathComponent("holiday.mov")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: source)
        try #require(await model.load(link))
        let (disk, renamed) = (folder, URL(fileURLWithPath: "/Volumes/Renamed", isDirectory: true))
        model.volumeChanged(from: disk, to: renamed)
        #expect(model.url?.path == "/Volumes/Renamed/holiday.mov")
        #expect(model.errorMessage == nil)

        // The file can still be read without the disk of the link, but another disk can take its place.
        model.volumeChanged(from: renamed, to: nil)
        #expect(model.errorMessage == nil)
        model.volumeChanged(from: renamed, to: disk)
        #expect(model.url?.path == "/Volumes/Renamed/holiday.mov")
    }

    /// The message about them doesn't change while it's open.
    @Test func exportedFilesAreFoundAfterTheirDiskIsRenamed() async throws {
        let folder = try TestVideo.makeTemporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        startExport(of: model, to: folder)
        try await wait(for: "the export") { !model.isExporting }
        let files = try #require(model.exportResult?.files)
        #expect(model.currentPlaces(of: files) == files)

        let names = ["Renamed", "Again"].map { URL(fileURLWithPath: "/Volumes/\($0)", isDirectory: true) }
        model.volumeChanged(from: folder, to: names[0])
        model.volumeChanged(from: names[0], to: names[1])
        #expect(model.currentPlaces(of: files).map(\.path) == files.map { "/Volumes/Again/\($0.lastPathComponent)" })
    }

    /// Another disk had the name before, and was renamed first.
    @Test func exportedFilesAreNotLookedForOnAnotherDisk() async throws {
        let folder = try TestVideo.makeTemporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        startExport(of: model, to: folder)
        model.volumeChanged(from: folder, to: URL(fileURLWithPath: "/Volumes/Other", isDirectory: true))
        model.volumeChanged(from: URL(fileURLWithPath: "/Volumes/Old", isDirectory: true), to: folder)
        try await wait(for: "the export") { !model.isExporting }
        let files = try #require(model.exportResult?.files)
        #expect(model.currentPlaces(of: files) == files)
    }

    @Test func theChosenFolderIsNotFollowedToAnotherDisk() {
        let (disk, renamed) = (URL(fileURLWithPath: "/Volumes/A"), URL(fileURLWithPath: "/Volumes/B"))
        let folder = disk.appendingPathComponent("exports", isDirectory: true)
        model.chosenExportFolder = folder
        model.volumeChanged(from: URL(fileURLWithPath: "/Volumes/Other"), to: nil)
        model.volumeChanged(from: disk, to: renamed)
        #expect(model.exportFolder?.path == "/Volumes/B/exports")

        // Another disk with the same name takes its place, and is renamed.
        model.chosenExportFolder = folder
        model.volumeChanged(from: disk, to: nil)
        model.volumeChanged(from: disk, to: renamed)
        #expect(model.exportFolder == folder)
    }

    @Test(arguments: [("/Volumes/A/b/c.mov", "/Volumes/New/b/c.mov"), ("/Volumes/A", "/Volumes/New"),
                      ("/Volumes/AB/c.mov", "/Volumes/AB/c.mov"), ("/Users/A/c.mov", "/Users/A/c.mov")])
    func onlyFilesOnARenamedDiskMove(path: String, expected: String) {
        let moved = EditorModel.moved(URL(fileURLWithPath: path), from: URL(fileURLWithPath: "/Volumes/A"),
                                      to: URL(fileURLWithPath: "/Volumes/New"))
        #expect(moved.path == expected)
    }

    @Test func aVideoOpensIfItsDiskIsRenamedButStaysInPlace() async throws {
        let volume = try #require(try source.resourceValues(forKeys: [.volumeURLKey]).volume)
        model.seek(to: 1)
        model.splitSelectedSegment()
        model.confirmDiscardingSegments = { [model] _ in
            model.volumeChanged(from: volume, to: volume)
            return true
        }
        #expect(await model.load(source))
        #expect(model.errorMessage == nil)
    }

    @Test func playingAFailedVideoSaysSoAgain() async throws {
        let missing = AVPlayerItem(url: URL(fileURLWithPath: "/nonexistent/missing.mov"))
        model.player.replaceCurrentItem(with: missing)
        try await wait(for: "the failure") { missing.status == .failed }
        for _ in 0..<2 {
            #expect(model.errorMessage == nil)
            model.togglePlay()
            #expect(model.errorMessage != nil)
            model.dismissError()
        }
    }

    @Test func aVideoThatStopsPlayingIsReportedOnce() async throws {
        let old = try #require(model.player.currentItem)
        try #require(await model.load(source))
        try await waitForPlayer()
        func fail(_ item: AVPlayerItem?) async throws {
            NotificationCenter.default.post(name: AVPlayerItem.failedToPlayToEndTimeNotification, object: item)
            try await Task.sleep(for: .milliseconds(100))
        }
        try await fail(old)
        #expect(model.errorMessage == nil)

        model.player.play()
        try await fail(model.player.currentItem)
        #expect(model.errorMessage?.contains(source.lastPathComponent) == true)
        #expect(model.player.timeControlStatus == .paused)
        try await fail(model.player.currentItem)
        model.dismissError()
        #expect(model.errorMessage == nil)
    }

    /// The player may say so on any thread.
    @Test func aVideoThatStopsPlayingIsReportedFromAnotherThread() async throws {
        try #require(await model.load(source))
        try await waitForPlayer()
        let item = model.player.currentItem
        DispatchQueue.global().async {
            NotificationCenter.default.post(name: AVPlayerItem.failedToPlayToEndTimeNotification, object: item)
        }
        try await wait(for: "the error") { model.errorMessage != nil }
    }

    // MARK: Export folder

    @Test func theChosenExportFolderIsKeptUntilAnotherVideoIsOpened() async throws {
        let folder = try TestVideo.makeTemporaryFolder()
        let other = try await TestVideo.make(seconds: 1)
        defer {
            try? FileManager.default.removeItem(at: folder)
            try? FileManager.default.removeItem(at: other)
        }
        #expect(model.exportFolder == source.deletingLastPathComponent())

        model.chosenExportFolder = folder
        model.presentExportSheet()
        startExport(of: model, to: try #require(model.exportFolder))
        try await wait(for: "export") { !model.isExporting }
        #expect(model.exportFolder == folder)

        await model.load(URL(fileURLWithPath: "/nonexistent/missing.mp4"))
        #expect(model.exportFolder == folder)

        await model.load(other)
        #expect(model.exportFolder == other.deletingLastPathComponent())
    }

    // MARK: Interrupting an export

    private func startExport(of model: EditorModel, to folder: URL, mode: ExportMode = .merge,
                             container: ContainerFormat = .mov) {
        model.isExportSheetPresented = true
        model.export(with: ExportOptions(mode: mode, container: container, cutMode: .precise, folder: folder))
    }

    private func loadIncompleteVideo(from original: URL, in folder: URL) async throws {
        let video = try await TestVideo.exportWithHeaderFirst(AVURLAsset(url: original), in: folder)
        try TestVideo.keepFrames(0.6, of: video)
        try #require(await model.load(video))
        try await waitForKeyframes()
    }

    private func stopExport(of model: EditorModel) async throws {
        model.cancelExport()
        try await wait(for: "stop") { !model.isExporting }
    }

    /// The folder's disk may take long to respond before the first one is set.
    @Test func anExportDoesNotStartWithTheStatusOfTheLastOne() async throws {
        let folder = try TestVideo.makeTemporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        for _ in 0..<2 {
            startExport(of: model, to: folder, mode: .separate)
            #expect(model.exportStatus == String(localized: "Exporting…"))
            try await wait(for: "export") { !model.isExporting }
        }
    }

    /// Exports two segments, running `action` just before the second one starts.
    private func exportTwoSegments(to folder: URL, splitAt time: Double = 1,
                                   beforeSecond action: @escaping () -> Void) async throws {
        model.seek(to: time)
        model.splitSelectedSegment()
        // After the first two, the status changes once per segment, just before its export starts.
        var started = 0
        let observation = model.$exportStatus.dropFirst(2).sink { _ in
            started += 1
            if started == 2 { action() }
        }
        defer { observation.cancel() }
        startExport(of: model, to: folder, mode: .separate)
        try await wait(for: "export") { !model.isExporting }
        #expect(started == 2)
    }

    /// All of a merged video is what was opened, even if there's another video at its URL by now, or none.
    @Test(arguments: [false, true])
    func aMergeGoesOnWithTheFileThatWasOpened(isReplaced: Bool) async throws {
        let folder = try TestVideo.makeTemporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let video = folder.appendingPathComponent("open.mov")
        try FileManager.default.copyItem(at: source, to: video)
        try #require(await model.load(video))
        try await waitForKeyframes()
        try FileManager.default.moveItem(at: video, to: folder.appendingPathComponent("renamed.mov"))
        if isReplaced {
            let other = try await TestVideo.make(seconds: 2, frameDuration: CMTime(value: 1, timescale: 10))
            try FileManager.default.moveItem(at: other, to: video)
        }

        model.segments = [Segment(start: 0, end: 0.5, colorIndex: 0), Segment(start: 1, end: 1.5, colorIndex: 1)]
        startExport(of: model, to: folder)
        try await wait(for: "export") { !model.isExporting }
        #expect(model.errorMessage == nil)
        let output = try #require(model.exportResult?.files.first)
        for (time, original) in [(0.25, 0.25), (0.75, 1.25)] {
            try await expectSameFrame(in: output, at: time, as: source, at: original)
        }
    }

    @Test func openingAnotherVideoIsRefusedWhileExporting() async throws {
        let folder = try TestVideo.makeTemporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        startExport(of: model, to: folder)
        #expect(model.isExporting)
        #expect(!model.open(source))
        #expect(beepCount == 1)

        try await stopExport(of: model)
        #expect(model.open(source))
    }

    /// Whether it finishes or is cancelled.
    @Test(arguments: [false, true])
    func theMacDoesNotGoToSleepDuringAnExport(isCancelled: Bool) async throws {
        let folder = try TestVideo.makeTemporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        try #require(await model.load(source))
        model.exportActivityReason = "kerf-test-\(UUID().uuidString)"
        func preventsSleep() throws -> Bool {
            var result: Unmanaged<CFDictionary>?
            try #require(IOPMCopyAssertionsByProcess(&result) == kIOReturnSuccess)
            let processes = try #require(result?.takeRetainedValue() as? [Int: [[String: Any]]])
            return (processes[Int(getpid())] ?? []).contains {
                $0[kIOPMAssertionNameKey] as? String == model.exportActivityReason
                    && $0[kIOPMAssertionTypeKey] as? String == kIOPMAssertPreventUserIdleSystemSleep
            }
        }
        let volume = StuckVolume()
        defer { volume.release() }
        model.findUniqueURL = { folder, baseName, suffix, ext in
            volume.block()
            return Exporter.uniqueURL(in: folder, baseName: baseName, suffix: suffix, ext: ext)
        }
        #expect(try !preventsSleep())
        startExport(of: model, to: folder)
        try await wait(for: "the export to start") { volume.wasAsked }
        #expect(try preventsSleep())
        if isCancelled { model.cancelExport() } else { volume.release() }
        try await wait(for: "the end") { !model.isExporting }
        #expect((model.exportResult == nil) == isCancelled)
        #expect(try !preventsSleep())
    }

    @Test func cancellingShowsUntilTheExportHasStopped() async throws {
        let folder = try TestVideo.makeTemporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        startExport(of: model, to: folder)
        #expect(!model.isCancellingExport)
        model.cancelExport()
        #expect(model.isExporting && model.isCancellingExport)
        try await wait(for: "stop") { !model.isExporting }
        #expect(!model.isCancellingExport)
    }

    @Test func theFileBeingOpenedIsKnownUntilItIsOpen() async throws {
        var loading: [URL?] = []
        let observation = model.$loadingURL.dropFirst().sink { loading.append($0) }
        defer { observation.cancel() }
        await model.load(source)
        #expect(loading.contains(source))
        #expect(model.loadingURL == nil)

        let missing = URL(fileURLWithPath: "/nonexistent/missing.mp4")
        await model.load(missing)
        #expect(loading.contains(missing))
        #expect(model.loadingURL == nil)

        // An export gives up on a video that is still loading.
        let folder = try TestVideo.makeTemporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let load = Task { await model.load(source) }
        // `wait` could look too late.
        await Task.yield()
        #expect(model.loadingURL == source)
        startExport(of: model, to: folder)
        #expect(model.loadingURL == nil)
        #expect(await !load.value)
        try await stopExport(of: model)
    }

    @Test func nothingChangesBehindTheExportOptions() async throws {
        model.presentExportSheet()
        #expect(!model.canEdit)
        #expect(!model.handleKey(try #require(keyEvent("i", keyCode: 34))))
        #expect(!model.open(source))
        #expect(beepCount == 1)

        model.isExportSheetPresented = false
        #expect(model.canEdit)
        #expect(model.open(source))
    }

    /// A button that was pressed before still acts when it's released.
    @Test func nothingIsExportedOnceTheOptionsAreClosed() async throws {
        let folder = try TestVideo.makeTemporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let options = ExportOptions(mode: .merge, container: .mov, cutMode: .precise, folder: folder)
        model.export(with: options)
        #expect(!model.isExporting)

        model.presentExportSheet()
        model.togglePlay()
        #expect(model.player.timeControlStatus == .paused)
        model.isExportSheetPresented = false

        // Nor behind the question whether to discard the segments.
        model.seek(to: 1)
        model.splitSelectedSegment()
        var wasAsked = false
        model.confirmDiscardingSegments = { [model] _ in
            wasAsked = true
            model.presentExportSheet()
            #expect(!model.isExportSheetPresented)
            model.export(with: options)
            #expect(!model.isExporting)
            return false
        }
        #expect(await !model.load(source))
        #expect(wasAsked)
    }

    @Test func theExportOptionsNeedSegments() throws {
        model.setEnabled(false, for: try #require(model.segments.first).id)
        model.presentExportSheet()
        #expect(!model.isExportSheetPresented)
    }

    @Test func theExportOptionsPausePlayback() {
        model.togglePlay()
        #expect(model.player.timeControlStatus != .paused)
        model.presentExportSheet()
        #expect(model.player.timeControlStatus == .paused)
    }

    @Test func theExportOptionsAreNotOpenedOverAnAlert() {
        func makeWindow() -> NSWindow {
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 200, height: 100),
                                  styleMask: .titled, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            return window
        }
        let window = makeWindow(), alert = makeWindow()
        window.orderFront(nil)
        defer { window.close() }
        window.beginSheet(alert)
        model.presentExportSheet()
        #expect(!model.isExportSheetPresented)
        #expect(beepCount == 1)

        window.endSheet(alert)
        model.presentExportSheet()
        #expect(model.isExportSheetPresented)
    }

    /// The options were opened for the previous video.
    @Test func aPendingLoadClosesTheExportOptions() async throws {
        let other = try await TestVideo.make(seconds: 1)
        defer { try? FileManager.default.removeItem(at: other) }
        let loading = Task { await model.load(other) }
        await Task.yield()
        model.presentExportSheet()
        _ = await loading.value
        #expect(model.url == other)
        #expect(!model.isExportSheetPresented)
    }

    /// The open passed its check before the export began, but its load finishes during it.
    @Test func aPendingLoadDoesNotInterruptAnExport() async throws {
        let other = try await TestVideo.make(seconds: 1)
        let folder = try TestVideo.makeTemporaryFolder()
        defer {
            try? FileManager.default.removeItem(at: other)
            try? FileManager.default.removeItem(at: folder)
        }
        let loading = Task { await model.load(other) }
        await Task.yield()
        startExport(of: model, to: folder)
        _ = await loading.value
        #expect(model.url == source)

        try await wait(for: "export") { !model.isExporting }
        guard case .finished(let files) = model.exportResult else {
            Issue.record("Not reported as finished: \(String(describing: model.exportResult))")
            return
        }
        #expect(files.count == 1)
    }

    @Test func aSegmentWithoutPictureAndSoundIsNamedAndTheOthersAreExported() async throws {
        let folder = try TestVideo.makeTemporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let video = try await TestVideo.makeWithGap(from: source, in: folder)
        try #require(await model.load(video))
        for time in [0.7, 1.3] {
            model.seek(to: time)
            model.splitSelectedSegment()
        }
        try #require(model.segments.count == 3)
        startExport(of: model, to: folder, mode: .separate)
        try await wait(for: "export") { !model.isExporting }

        #expect(model.exportResult == nil)
        #expect(model.exportedDespiteError.count == 2)
        let message = try #require(model.errorMessage)
        #expect(message.contains("#2") && !message.contains("#1") && !message.contains("#3"))
        #expect(message.contains(try #require(ExportError.noPictureOrSound.errorDescription)))
    }

    /// Which of the videos show a frame too early is up to the encoder.
    @Test func aFrameThatMayAppearTooEarlyIsMentioned() async throws {
        let folder = try TestVideo.makeTemporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        var isMentioned = false
        for count in Int64(17)...20 where !isMentioned {
            let still = try await TestVideo.makeStill(framesBeforeCut: count, codec: .hevc, keepsFrameOrder: false)
            defer { try? FileManager.default.removeItem(at: still) }
            try #require(await model.load(still))
            model.exportResult = nil
            for time in [1.25, 2.45] {
                model.seek(to: time)
                model.splitSelectedSegment()
            }
            try #require(model.segments.count == 3)
            model.moveEdge(of: model.segments[1].id, start: 1.4)
            model.moveEdge(of: model.segments[2].id, start: 2.5)
            model.cutPlacements = [.unchanged]
            startExport(of: model, to: folder)
            try await wait(for: "export") { !model.isExporting }
            let result = try #require(model.exportResult)
            let name = try #require(result.files.first).lastPathComponent
            if case .finishedWithEarlyFrame(_, let seconds) = result {
                isMentioned = true
                #expect(result.message.contains(name) && result.message.contains(TimeFormat.string(seconds)))
                // They may have to be exported again.
                #expect(model.hasSegmentsToLose)
            } else {
                #expect(result.message == name)
                #expect(!model.hasSegmentsToLose)
            }
        }
        #expect(isMentioned)
    }

    /// Segments can overlap, and there can be hundreds.
    @Test func onlyAFewTimesAreListed() {
        #expect(EditorModel.list(ofTimes: [1, 1, 2, 1]) == ["00:00:01.000", "00:00:02.000"].formatted(.list(type: .and)))
        let ten = (0..<10).map { TimeFormat.string(Double($0)) }
        #expect(EditorModel.list(ofTimes: (0..<10).map(Double.init) + [3]) == ten.formatted(.list(type: .and)))
        #expect(EditorModel.list(ofTimes: (0..<300).map(Double.init)) == ten.joined(separator: ", ") + ", …")
    }

    /// The export itself reports no error.
    @Test(arguments: [ExportMode.separate, .merge])
    func lostPicturesAreMentioned(mode: ExportMode) async throws {
        let folder = try TestVideo.makeTemporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let stream = try await TestVideo.makeTransportStream(seconds: 20, damagedPackets: 150, in: folder)
        try #require(await model.load(stream))
        for (end, isIncluded) in [(model.duration, true), (2, false)] {
            model.segments = [Segment(start: 0.5, end: end, colorIndex: 0)]
            startExport(of: model, to: folder, mode: mode)
            try await wait(for: "the export") { !model.isExporting }
            #expect(model.errorMessage == nil)
            let result = try #require(model.exportResult)
            #expect((model.exportPictureNote != nil) == isIncluded)
            // They may have to be cut in another way.
            #expect(model.hasSegmentsToLose == isIncluded)
            #expect((model.withExportNotes(result.message) != result.message) == isIncluded)
            model.exportResult = nil
        }
    }

    /// The file is saved already then, and nothing else tells that it isn't complete.
    @Test(arguments: [ExportMode.separate, .merge])
    func lostPicturesAreMentionedEvenIfCancelledOnceSaved(mode: ExportMode) async throws {
        let folder = try TestVideo.makeTemporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let exports = folder.appendingPathComponent("exports")
        try FileManager.default.createDirectory(at: exports, withIntermediateDirectories: false)
        let stream = try await TestVideo.makeTransportStream(seconds: 20, damagedPackets: 150, in: folder)
        try #require(await model.load(stream))
        model.segments = [Segment(start: 0.5, end: model.duration, colorIndex: 0)]
        var wasCancelled = false
        let observation = model.exportProgress.$fraction.sink { [model] fraction in
            let files = try? FileManager.default.contentsOfDirectory(at: exports, includingPropertiesForKeys: nil,
                                                                     options: .skipsHiddenFiles)
            guard fraction == 1, files?.contains(where: { $0.pathExtension == "mov" }) == true else { return }
            wasCancelled = true
            model.cancelExport()
        }
        defer { observation.cancel() }
        startExport(of: model, to: exports, mode: mode)
        try await wait(for: "the export") { !model.isExporting }
        #expect(wasCancelled)
        #expect(model.exportResult != nil)
        #expect(model.exportPictureNote != nil)
        #expect(model.hasSegmentsToLose)
    }

    @Test func stoppingAnExportWaitsForItsCleanUp() async throws {
        let folder = try TestVideo.makeTemporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        startExport(of: model, to: folder)
        try await stopExport(of: model)
        #expect(!model.isExporting)
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path).isEmpty)
        #expect(model.errorMessage == nil)
    }

    /// The sound from 2 to 3 s lasts `factor` times as long.
    private func makeWithSlowedSound(isCompressed: Bool, factor: Double, in folder: URL) async throws -> URL {
        let video = try await TestVideo.makeWithSound(seconds: 4, compressed: isCompressed, in: folder)
        let movie = AVMutableMovie(url: video)
        // Only the sound, as the pictures could keep the video from being saved.
        let track = try #require(try await movie.loadTracks(withMediaType: .audio).first)
        track.scaleTimeRange(range(2, 3), toDuration: CMTime(seconds: factor, preferredTimescale: 600))
        try movie.writeHeader(to: video, fileType: .mov, options: .addMovieHeaderToDestination)
        return video
    }

    /// The steps of a gradual change are too short to add much each. The system gets them wrong even if the
    /// sound isn't compressed.
    @Test(arguments: [true, false])
    func soundSlowedInShortStepsIsMentioned(isCompressed: Bool) async throws {
        let folder = try TestVideo.makeTemporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let video = try await TestVideo.makeWithSound(seconds: 4, compressed: isCompressed, in: folder)
        let movie = AVMutableMovie(url: video)
        let track = try #require(try await movie.loadTracks(withMediaType: .audio).first)
        TestVideo.slowDownInShortSteps(track, from: 2, count: 20)
        try movie.writeHeader(to: video, fileType: .mov, options: .addMovieHeaderToDestination)
        try #require(await model.load(video))
        startExport(of: model, to: folder, mode: .separate)
        try await wait(for: "the export") { !model.isExporting }
        #expect(model.exportResult != nil)
        #expect(model.exportSoundNote != nil)
    }

    /// The system lets compressed sound play too early where it was slowed down.
    @Test(arguments: [(true, 2.0, true), (true, 0.5, false), (false, 2.0, false), (true, 1.0, false)])
    func slowedSoundIsMentioned(isCompressed: Bool, factor: Double, isMentioned: Bool) async throws {
        let folder = try TestVideo.makeTemporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        try #require(await model.load(try await makeWithSlowedSound(isCompressed: isCompressed, factor: factor, in: folder)))

        // With and without the slower part.
        for (end, isIncluded) in [(3.5, true), (1.5, false)] {
            model.segments = [Segment(start: 0.5, end: end, colorIndex: 0)]
            startExport(of: model, to: folder, mode: .separate)
            try await wait(for: "the export") { !model.isExporting }
            #expect(model.errorMessage == nil)
            #expect(model.exportResult != nil)
            #expect((model.exportSoundNote != nil) == (isMentioned && isIncluded))
            model.exportResult = nil
        }
    }

    /// The list is only sorted at the end of a drag, but the export can begin before.
    @Test func errorsNameTheRowsOfTheSortedList() async throws {
        let long = try await TestVideo.make(seconds: 4)
        let folder = try TestVideo.makeTemporaryFolder()
        defer {
            try? FileManager.default.removeItem(at: long)
            try? FileManager.default.removeItem(at: folder)
        }
        try await loadIncompleteVideo(from: long, in: folder)
        let missing = try #require(model.missingRanges.first?.lowerBound)
        model.segments = [Segment(start: 0, end: 4, colorIndex: 0), Segment(start: 0.5, end: 1, colorIndex: 1)]
        model.moveEdge(of: model.segments[0].id, start: missing)
        startExport(of: model, to: folder, mode: .separate)
        try await wait(for: "export") { !model.isExporting }
        #expect(model.segments.map(\.colorIndex) == [1, 0])
        #expect(model.errorMessage?.contains("#2") == true, "\(model.errorMessage ?? "")")
    }

    /// One segment that includes a missing part doesn't keep the others from being exported.
    /// That is still told apart from an unreadable video after the disk was renamed.
    @Test(arguments: [false, true])
    func theOtherSegmentsAreExportedIfOneCannotBe(isRenamed: Bool) async throws {
        let folder = try TestVideo.makeTemporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let disk = folder.appendingPathComponent("disk", isDirectory: true)
        try FileManager.default.createDirectory(at: disk, withIntermediateDirectories: false)
        let long = try await TestVideo.make(seconds: 4)
        defer { try? FileManager.default.removeItem(at: long) }
        try await loadIncompleteVideo(from: long, in: disk)
        let missing = try #require(model.missingRanges.first?.lowerBound)
        if isRenamed {
            let renamed = folder.appendingPathComponent("renamed", isDirectory: true)
            try FileManager.default.moveItem(at: disk, to: renamed)
            model.volumeChanged(from: disk, to: renamed)
        }
        let output = folder.appendingPathComponent("output")
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: false)

        // The second one isn't enabled, but counts for the numbers in the list.
        model.segments = [Segment(start: 0, end: missing + 0.2, colorIndex: 0),
                          Segment(start: 0.1, end: 0.4, colorIndex: 1),
                          Segment(start: 0.5, end: 1, colorIndex: 2),
                          Segment(start: 1, end: 1.5, colorIndex: 3),
                          Segment(start: missing, end: 4, colorIndex: 4)]
        model.setEnabled(false, for: model.segments[1].id)
        startExport(of: model, to: output, mode: .separate)
        try await wait(for: "export") { !model.isExporting }

        let files = try FileManager.default.contentsOfDirectory(atPath: output.path)
        #expect(files.count == 2)
        #expect(Set(model.exportedDespiteError.map(\.lastPathComponent)) == Set(files))
        #expect(model.exportResult == nil)
        let message = try #require(model.errorMessage)
        let reason = try #require(ExportError.incompleteVideo.errorDescription)
        #expect(message.components(separatedBy: reason).count == 2, "The reason is given once: \(message)")
        #expect(message.contains("#1, #5"), "\(message)")
        #expect(!message.contains("#2") && !message.contains("#3") && !message.contains("#4"), "\(message)")
        model.dismissError()
        #expect(model.errorMessage == nil)

        // Only those that weren't exported would be lost.
        model.segments.remove(atOffsets: [0, 1, 4])
        #expect(!model.hasSegmentsToLose)
    }

    /// Cancelled before or after one that can be exported was saved.
    @Test(arguments: [0, 1])
    func cancellingStillTellsWhichSegmentsFailed(saved: Int) async throws {
        let folder = try TestVideo.makeTemporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        try await loadIncompleteVideo(from: source, in: folder)
        model.segments = [Segment(start: 0, end: 2, colorIndex: 0), Segment(start: 0.1, end: 0.4, colorIndex: 1),
                          Segment(start: 0.2, end: 0.4, colorIndex: 2)]
        var started = 0
        let observation = model.$exportStatus.dropFirst(2).sink { [model] _ in
            started += 1
            if started == saved + 2 { model.cancelExport() }
        }
        defer { observation.cancel() }
        startExport(of: model, to: folder, mode: .separate)
        try await wait(for: "export") { !model.isExporting }

        #expect(model.exportResult == nil)
        #expect(model.exportedDespiteError.count == saved)
        let message = try #require(model.errorMessage)
        #expect(message.contains("#1") && !message.contains("#2") && !message.contains("#3"), "\(message)")
        #expect(message.contains(try #require(ExportError.incompleteVideo.errorDescription)))
        #expect(message.hasSuffix(String(localized: "Segments exported before you cancelled: \(saved) of \(3)")))
    }

    /// If none can be exported, a list of them wouldn't add anything.
    @Test func ifNoSegmentCanBeExportedOnlyTheReasonIsGiven() async throws {
        let folder = try TestVideo.makeTemporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        try await loadIncompleteVideo(from: source, in: folder)
        model.segments = [Segment(start: 0, end: 2, colorIndex: 0), Segment(start: 0.5, end: 2, colorIndex: 1)]
        startExport(of: model, to: folder, mode: .separate)
        try await wait(for: "export") { !model.isExporting }
        #expect(model.errorMessage == ExportError.incompleteVideo.errorDescription)
        #expect(model.exportedDespiteError.isEmpty)
        #expect(model.hasSegmentsToLose)
    }

    @Test func eachReasonIsGivenOnceWithItsSegments() {
        var failures = ExportFailures()
        #expect(failures.isEmpty)
        for number in 1...12 { failures.add("A", segment: number) }
        failures.add("B", segment: 13)
        failures.add("A", segment: nil)
        let parts = failures.message(exported: 1, of: 20).components(separatedBy: "\n\n")
        #expect(parts.count == 4)
        #expect(parts[0].contains("#1, #2,") && parts[0].hasSuffix("#10, …\nA"))
        #expect(parts[1].hasSuffix("#13\nB"))
        #expect(parts[2] == "A")
        #expect(parts[3].contains("1") && parts[3].contains("20"))
    }

    @Test(arguments: [(ExportError.incompleteVideo, true), (ExportError.failed, true),
                      (ExportError.incompleteTimecodeOrChapters, true),
                      (ExportError.incompleteTimecode, true),
                      (ExportError.folderNotFound("a"), false), (ExportError.unreadableVideo("a"), false),
                      (ExportError.unsupportedFileType(.mp4), false),
                      (AVError(.unknown), true), (AVError(.diskFull), false),
                      (CocoaError(.fileWriteOutOfSpace), false)] as [(any Error, Bool)])
    func anExportOnlyGoesOnIfOtherSegmentsMayWork(error: any Error, goesOn: Bool) {
        #expect(Exporter.mayOnlyAffectOneRange(error) == goesOn)
    }

    @Test func aFailedExportOffersTheFilesSavedBeforeIt() async throws {
        let folder = try TestVideo.makeTemporaryFolder()
        func setPermissions(_ mode: Int) {
            try? FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: folder.path)
        }
        defer {
            setPermissions(0o700)
            try? FileManager.default.removeItem(at: folder)
        }
        try await exportTwoSegments(to: folder) { setPermissions(0o500) }

        #expect(model.errorMessage != nil)
        #expect(model.exportResult == nil)
        let files = try FileManager.default.contentsOfDirectory(atPath: folder.path)
        #expect(files.count == 1)
        #expect(model.exportedDespiteError.map(\.lastPathComponent) == files)

        // Another error waits until this one is dismissed: an open alert doesn't change.
        let failure = try #require(model.errorMessage)
        let damaged = try TestVideo.makeDamaged()
        defer { try? FileManager.default.removeItem(at: damaged) }
        await model.load(damaged)
        // The same again isn't repeated.
        await model.load(damaged)
        #expect(model.errorMessage == failure)
        #expect(model.exportedDespiteError.map(\.lastPathComponent) == files)

        model.dismissError()
        #expect(model.errorMessage?.contains(damaged.lastPathComponent) == true)
        #expect(model.exportedDespiteError.isEmpty)
        // Its alert would get in the way.
        model.presentExportSheet()
        #expect(!model.isExportSheetPresented)
        model.dismissError()
        #expect(model.errorMessage == nil)
        #expect(model.exportedDespiteError.isEmpty)
    }

    /// Such as one on a network volume that lost its connection.
    @Test(arguments: [ExportMode.separate, .merge])
    func aFolderThatDoesNotRespondDoesNotFreezeTheApp(mode: ExportMode) async throws {
        let folder = try TestVideo.makeTemporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let volume = StuckVolume()
        defer { volume.release() }
        model.findUniqueURL = { folder, _, _, _ in
            volume.block()
            return folder.appendingPathComponent("cut.mov")
        }
        startExport(of: model, to: folder, mode: mode)
        try await wait(for: "lookup") { volume.wasAsked }

        try await stopExport(of: model)
        #expect(!volume.hasAnswered)
        #expect(model.exportResult == nil)
        #expect(model.errorMessage == nil)
    }

    /// The same, but once the export itself has begun.
    @Test(arguments: [ExportMode.separate, .merge])
    func cancellingDoesNotWaitForeverForAFolderThatDoesNotRespond(mode: ExportMode) async throws {
        let folder = try TestVideo.makeTemporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let volume = StuckVolume()
        defer { volume.release() }
        let workFolder = OSAllocatedUnfairLock<URL?>(initialState: nil)
        model.makeWorkFolder = { url in
            volume.block()
            let made = try WorkFolders().make(for: url)
            workFolder.withLock { $0 = made }
            return made
        }
        model.cancelLimit = .milliseconds(100)
        startExport(of: model, to: folder, mode: mode)
        try await wait(for: "work folder") { volume.wasAsked }

        try await stopExport(of: model)
        #expect(!volume.hasAnswered)
        #expect(!model.isCancellingExport)
        #expect(model.exportResult == nil)
        #expect(model.errorMessage == nil)

        // Once the volume responds again, nothing is left there.
        volume.release()
        try await wait(for: "cleanup") {
            workFolder.withLock { $0 }.map { !FileManager.default.fileExists(atPath: $0.path) } ?? false
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path).isEmpty)
    }

    @Test func cancellingAfterTheFirstFileSaysSo() async throws {
        let folder = try TestVideo.makeTemporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        try await exportTwoSegments(to: folder) { [model] in model.cancelExport() }

        guard case .cancelled(let files, segmentCount: 2) = model.exportResult else {
            Issue.record("Not reported as cancelled: \(String(describing: model.exportResult))")
            return
        }
        #expect(files.map(\.lastPathComponent) == (try FileManager.default.contentsOfDirectory(atPath: folder.path)))
        #expect(files.count == 1)
        #expect(model.errorMessage == nil)
    }

    /// Also in a file that was saved before the export was cancelled.
    @Test func slowedSoundIsMentionedAfterCancelling() async throws {
        let folder = try TestVideo.makeTemporaryFolder()
        let output = try TestVideo.makeTemporaryFolder()
        defer { [folder, output].forEach { try? FileManager.default.removeItem(at: $0) } }
        try #require(await model.load(try await makeWithSlowedSound(isCompressed: true, factor: 2, in: folder)))
        try await exportTwoSegments(to: output, splitAt: 3.5) { [model] in model.cancelExport() }

        guard case .cancelled(let files, segmentCount: 2) = model.exportResult else {
            Issue.record("Not reported as cancelled: \(String(describing: model.exportResult))")
            return
        }
        #expect(files.count == 1)
        #expect(model.exportSoundNote != nil)
    }

    @Test func editingWaitsForTheExport() async throws {
        let folder = try TestVideo.makeTemporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        #expect(model.canEdit)
        startExport(of: model, to: folder)
        #expect(!model.canEdit)
        try await stopExport(of: model)
        #expect(model.canEdit)
    }

    /// The app that hosts the tests has no video open.
    @Test(arguments: ["Playback", "Segment"])
    func theEditingMenusAreDisabledWithoutAVideo(title: String) throws {
        let localized = Bundle.main.localizedString(forKey: title, value: nil, table: nil)
        let menu = try #require(NSApp.mainMenu?.items.first { $0.title == localized }?.submenu)
        menu.delegate?.menuNeedsUpdate?(menu)
        menu.update()
        let items = menu.items.filter { !$0.isSeparatorItem }
        #expect(!items.isEmpty)
        #expect(items.allSatisfy { !$0.isEnabled })
    }

    @Test func quittingAsksOnlyWhileExporting() async throws {
        let folder = try TestVideo.makeTemporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let delegate = AppDelegate()
        var asked = 0
        delegate.confirmQuitWhileExporting = { asked += 1; return false }
        await delegate.model.load(source)
        #expect(delegate.applicationShouldTerminate(NSApp) == .terminateNow)
        #expect(asked == 0)

        startExport(of: delegate.model, to: folder)
        #expect(delegate.applicationShouldTerminate(NSApp) == .terminateCancel)
        #expect(asked == 1)
        #expect(delegate.model.isExporting)
        try await stopExport(of: delegate.model)
    }

    @Test func quittingAsksBeforeLosingSegments() async throws {
        let folder = try TestVideo.makeTemporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let delegate = AppDelegate()
        let model = delegate.model
        var asked = 0
        var answer = false
        delegate.confirmQuitLosingSegments = { asked += 1; return answer }
        await model.load(source)
        #expect(delegate.applicationShouldTerminate(NSApp) == .terminateNow)
        #expect(asked == 0)
        #expect(!delegate.lossesWhileExporting.contains(model.segmentsLostNote))

        model.seek(to: 1)
        model.splitSelectedSegment()
        #expect(delegate.applicationShouldTerminate(NSApp) == .terminateCancel)
        #expect(asked == 1)
        answer = true
        #expect(delegate.applicationShouldTerminate(NSApp) == .terminateNow)
        #expect(asked == 2)

        // During an export, there is one question only, which mentions them.
        #expect(delegate.lossesWhileExporting.contains(model.segmentsLostNote))
        var askedWhileExporting = 0
        delegate.confirmQuitWhileExporting = { askedWhileExporting += 1; return false }
        startExport(of: model, to: folder)
        #expect(delegate.applicationShouldTerminate(NSApp) == .terminateCancel)
        #expect(askedWhileExporting == 1)
        try await wait(for: "export") { !model.isExporting }
        // Now they are all exported.
        #expect(delegate.applicationShouldTerminate(NSApp) == .terminateNow)
        #expect(asked == 2)
    }

    /// Otherwise it would ask about the segments, too.
    @Test func noVideoCanBeOpenedBehindTheQuestionWhetherToQuit() async throws {
        let delegate = AppDelegate()
        let model = delegate.model
        model.beep = {}
        await model.load(source)
        model.seek(to: 1)
        model.splitSelectedSegment()
        var asked = 0
        delegate.confirmQuitLosingSegments = { [source] in
            asked += 1
            #expect(!model.canOpen)
            #expect(!model.open(source))
            return false
        }
        #expect(delegate.applicationShouldTerminate(NSApp) == .terminateCancel)
        #expect(asked == 1)
        #expect(model.canOpen)
        #expect(model.canEdit)
    }

    /// One that was already being opened.
    @Test func aVideoWaitsForTheQuestionWhetherToQuit() async throws {
        let other = try await TestVideo.make(seconds: 1)
        defer { try? FileManager.default.removeItem(at: other) }
        let model = EditorModel()
        await model.load(source)
        model.seek(to: 1)
        model.splitSelectedSegment()
        var asked = 0
        model.confirmDiscardingSegments = { _ in asked += 1; return true }
        model.isAskingToQuit = true
        let loading = Task { await model.load(other) }
        try await Task.sleep(for: .milliseconds(500))
        #expect(asked == 0)
        #expect(model.url == source)
        model.isAskingToQuit = false
        #expect(await loading.value)
        #expect(asked == 1)
        #expect(model.url == other)
    }

    /// Otherwise its question would open behind the panel, and the video chosen there would be refused.
    @Test func aVideoThatIsLoadingMakesWayForTheOneChosenInThePanel() async throws {
        let slow = try await TestVideo.make(seconds: 1)
        let chosen = try await TestVideo.make(seconds: 1)
        defer { [slow, chosen].forEach { try? FileManager.default.removeItem(at: $0) } }
        let model = EditorModel()
        await model.load(source)
        model.seek(to: 1)
        model.splitSelectedSegment()
        var asked: [URL] = []
        model.confirmDiscardingSegments = { asked.append($0); return true }
        model.isChoosingFile = true
        let loading = Task { await model.load(slow) }
        try await Task.sleep(for: .milliseconds(500))
        #expect(asked.isEmpty)
        #expect(model.open(chosen))
        model.isChoosingFile = false
        #expect(await !loading.value)
        try await wait(for: "the chosen video") { model.url == chosen }
        #expect(asked == [chosen])
    }

    /// Otherwise the options would be closed, and the folder would be ignored.
    @Test func aVideoThatIsLoadingWaitsForTheFolderPanel() async throws {
        let slow = try await TestVideo.make(seconds: 1)
        defer { try? FileManager.default.removeItem(at: slow) }
        let model = EditorModel()
        await model.load(source)
        model.isExportSheetPresented = true
        model.isChoosingFile = true
        let loading = Task { await model.load(slow) }
        try await Task.sleep(for: .milliseconds(500))
        #expect(model.isExportSheetPresented)
        model.isChoosingFile = false
        #expect(await loading.value)
        #expect(!model.isExportSheetPresented)
    }

    /// Close All closes it before the question. SwiftUI may also have made a new window during the export.
    @Test func theWindowIsShownAgainIfTheExportGoesOn() async throws {
        let folder = try TestVideo.makeTemporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let delegate = AppDelegate()
        delegate.confirmQuitWhileExporting = { false }
        await delegate.model.load(source)
        startExport(of: delegate.model, to: folder)

        // As if SwiftUI had replaced the first one.
        let new = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 100, height: 100),
                           styleMask: [.titled, .closable, .miniaturizable], backing: .buffered, defer: false)
        let windows = NSApp.windows.filter { $0.isEditorWindow }
        try #require(windows.count > 1 && windows.last === new)
        let shown = windows.filter { $0.isVisible }
        defer {
            shown.forEach { $0.orderFront(nil) }
            new.orderOut(nil)
        }
        windows.forEach { $0.orderOut(nil) }
        // The second time, it's there already.
        for _ in 0..<2 {
            #expect(delegate.applicationShouldTerminate(NSApp) == .terminateCancel)
            #expect(windows.filter { $0.isVisible } == [new])
        }

        delegate.quitInsteadOfClosing(new)
        #expect(!new.styleMask.contains(.closable))
        try await stopExport(of: delegate.model)
    }

    /// It can't be continued anymore. The segments are still lost.
    @Test func quittingDoesNotAskAboutACancelledExport() async throws {
        let folder = try TestVideo.makeTemporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let delegate = AppDelegate()
        let model = delegate.model
        delegate.confirmQuitWhileExporting = { Issue.record("Asked about the export"); return false }
        var asked = 0
        var answer = false
        delegate.confirmQuitLosingSegments = { asked += 1; return answer }
        var hasQuit = false
        delegate.quit = { hasQuit = true }
        await model.load(source)
        model.seek(to: 1)
        model.splitSelectedSegment()
        startExport(of: model, to: folder)
        model.cancelExport()
        try #require(model.isExporting && model.isCancellingExport)
        #expect(delegate.applicationShouldTerminate(NSApp) == .terminateCancel)
        #expect(asked == 1)
        answer = true
        #expect(delegate.applicationShouldTerminate(NSApp) == .terminateLater)
        #expect(asked == 2)
        try await wait(for: "quit") { hasQuit }
        #expect(!model.isExporting)
    }

    /// Also with the Close command, which is `performClose`.
    @Test func theWindowCannotBeClosedDuringAnExportEvenIfHidden() {
        func window(_ style: NSWindow.StyleMask) -> NSWindow {
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 100, height: 100),
                                  styleMask: style, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            return window
        }
        // Never shown, so neither can become main.
        let editor = window([.titled, .closable, .miniaturizable])
        let other = window([.titled, .closable])
        defer {
            AppDelegate.allowClosing(true)
            [editor, other].forEach { $0.close() }
        }
        AppDelegate.allowClosing(false)
        #expect(!editor.styleMask.contains(.closable))
        #expect(other.styleMask.contains(.closable))
        AppDelegate.allowClosing(true)
        #expect(editor.styleMask.contains(.closable))
    }

    @Test func closingTheWindowQuitsInstead() async throws {
        let delegate = AppDelegate()
        var quits = 0
        delegate.startQuitting = { quits += 1 }
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 100, height: 100),
                              styleMask: [.titled, .closable], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        var closed = false
        let observation = NotificationCenter.default.publisher(for: NSWindow.willCloseNotification, object: window)
            .sink { _ in closed = true }
        defer { observation.cancel() }
        delegate.quitInsteadOfClosing(window)

        try #require(window.standardWindowButton(.closeButton)).performClick(nil)
        #expect(quits == 1)
        window.performClose(nil)
        #expect(quits == 2)

        // Quitting twice wouldn't wait for snapshots.
        await delegate.model.finishForQuitting(within: .zero)
        window.performClose(nil)
        #expect(quits == 2)
        #expect(!closed)
    }

    @Test func quittingWaitsForASnapshot() async throws {
        let folder = try TestVideo.makeTemporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let output = folder.appendingPathComponent("frame.png")
        let delegate = AppDelegate()
        await delegate.model.load(source)
        delegate.confirmQuitWhileExporting = { Issue.record("Asked without an export"); return false }
        var wasSaved: Bool?
        delegate.quit = { wasSaved = FileManager.default.fileExists(atPath: output.path) }

        delegate.model.saveSnapshot(of: try #require(delegate.model.asset), at: .zero, to: output)
        #expect(delegate.applicationShouldTerminate(NSApp) == .terminateLater)
        try await wait(for: "quit") { wasSaved != nil }
        #expect(wasSaved == true)
        #expect(!delegate.model.isSavingSnapshots)
        #expect(delegate.applicationShouldTerminate(NSApp) == .terminateNow)
    }

    /// Quitting wouldn't wait for it.
    @Test func nothingNewCanBeStartedWhileQuitting() async throws {
        let volume = StuckVolume()
        defer { volume.release() }
        let delegate = AppDelegate()
        let model = delegate.model
        model.beep = {}
        await model.load(source)
        model.writeSnapshot = { _, _ in volume.block() }
        var hasQuit = false
        delegate.quit = { hasQuit = true }
        model.presentExportSheet()

        model.saveSnapshot(of: try #require(model.asset), at: .zero, to: URL(fileURLWithPath: "/frame.png"))
        #expect(delegate.applicationShouldTerminate(NSApp) == .terminateLater)
        try await wait(for: "write") { volume.wasAsked }
        #expect(!hasQuit)
        #expect(!model.isExportSheetPresented)
        #expect(!model.canEdit)
        #expect(!model.canExport)
        #expect(!model.canSaveSnapshot)
        #expect(!model.open(source))

        volume.release()
        try await wait(for: "quit") { hasQuit }
    }

    /// As when both were on a hub that was connected again.
    @Test func theExportFolderIsNotTakenForOneOnAnotherDisk() async throws {
        let folder = try TestVideo.makeTemporaryFolder()
        let (first, second) = (folder.appendingPathComponent("first"), folder.appendingPathComponent("second"))
        defer {
            for url in [first, second] where FileManager.default.fileExists(atPath: url.path) {
                try? hdiutil("detach", url.path, "-force")
            }
            try? FileManager.default.removeItem(at: folder)
        }
        let disk = try await BlockingIO.runToEnd {
            let (disk, other) = (try makeDisk("disk", in: folder), try makeDisk("other", in: folder))
            try hdiutil("attach", disk.path, "-nobrowse", "-mountpoint", first.path)
            try hdiutil("attach", other.path, "-nobrowse", "-mountpoint", second.path)
            return disk
        }
        try FileManager.default.copyItem(at: source, to: first.appendingPathComponent("holiday.mov"))
        try #require(await model.load(first.appendingPathComponent("holiday.mov")))
        model.seek(to: 1)
        model.splitSelectedSegment()
        var unmounted: [String] = []
        let observation = NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didUnmountNotification)
            .compactMap { ($0.userInfo?[NSWorkspace.volumeURLUserInfoKey] as? URL)?.lastPathComponent }
            .sink { unmounted.append($0) }
        defer { observation.cancel() }
        let otherVolume = try #require(try second.resourceValues(forKeys: [.volumeURLKey]).volume)
        model.chosenExportFolder = otherVolume.appendingPathComponent("Exports", isDirectory: true)

        try await BlockingIO.runToEnd {
            try hdiutil("detach", second.path, "-force")
            try hdiutil("detach", first.path, "-force")
        }
        try await wait(for: "the disks") {
            model.errorMessage != nil && unmounted.contains("first") && unmounted.contains("second")
        }
        model.dismissError()
        try await BlockingIO.runToEnd { try hdiutil("attach", disk.path, "-nobrowse", "-mountpoint", second.path) }
        #expect(await model.load(second.appendingPathComponent("holiday.mov")))
        #expect(model.segments.count == 2)
        #expect(model.chosenExportFolder == nil)
    }

    /// It would ask about the segments once more.
    @Test func aPendingLoadDoesNotAskWhileQuitting() async throws {
        let volume = StuckVolume()
        defer { volume.release() }
        model.seek(to: 1)
        model.splitSelectedSegment()
        var questionCount = 0
        model.confirmDiscardingSegments = { _ in
            questionCount += 1
            return true
        }
        model.findOriginal = { url in
            volume.block()
            return url
        }
        let load = Task { await model.load(source) }
        try await wait(for: "the disk") { volume.wasAsked }
        await model.finishForQuitting(within: .zero)
        #expect(model.loadingURL == nil)
        volume.release()
        #expect(await !load.value)
        #expect(questionCount == 0)
        #expect(model.segments.count == 2)
    }

    @Test func aSnapshotThatIsStuckDoesNotPreventQuitting() async throws {
        let volume = StuckVolume()
        defer { volume.release() }
        model.writeSnapshot = { _, _ in volume.block() }
        model.saveSnapshot(of: try #require(model.asset), at: .zero, to: URL(fileURLWithPath: "/frame.png"))
        try await wait(for: "write") { volume.wasAsked }

        await model.finishForQuitting(within: .milliseconds(100))
        #expect(!volume.hasAnswered)
        #expect(model.isSavingSnapshots)
    }

    /// With no time to stop, the export is still running, as on a volume that doesn't respond.
    @Test func anExportThatDoesNotStopDoesNotPreventQuitting() async throws {
        let folder = try TestVideo.makeTemporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let delegate = AppDelegate()
        await delegate.model.load(source)
        delegate.confirmQuitWhileExporting = { true }
        delegate.quitLimit = .zero
        var wasExporting: Bool?
        delegate.quit = { wasExporting = delegate.model.isExporting }

        startExport(of: delegate.model, to: folder)
        #expect(delegate.applicationShouldTerminate(NSApp) == .terminateLater)
        try await wait(for: "quit") { wasExporting != nil }
        #expect(wasExporting == true)
        try await stopExport(of: delegate.model)
    }

    // MARK: Keyboard

    @Test func keyboardShortcutsEditSegments() throws {
        model.seek(to: 0.5)
        #expect(model.handleKey(try #require(keyEvent("i", keyCode: 34))))
        model.seek(to: 1.5)
        #expect(model.handleKey(try #require(keyEvent("o", keyCode: 31))))

        #expect(isApproximately(model.segments[0].start, 0.5, tolerance: 0.001))
        #expect(isApproximately(model.segments[0].end, 1.5, tolerance: 0.001))
    }

    @Test func aKeyIncludesTheSelectedSegmentInTheExportOrExcludesIt() throws {
        model.seek(to: 1)
        model.splitSelectedSegment()
        model.selectSegment(model.segments[0].id, seek: false)
        let event = try #require(keyEvent("e", keyCode: 14))

        #expect(model.handleKey(event))
        #expect(model.segments.map(\.isEnabled) == [false, true])
        #expect(model.handleKey(event))
        #expect(model.segments.map(\.isEnabled) == [true, true])
        #expect(beepCount == 0)

        model.selectSegment(nil, seek: false)
        #expect(model.handleKey(event))
        #expect(model.segments.map(\.isEnabled) == [true, true])
        #expect(beepCount == 1)
    }

    @Test(arguments: [("\u{7F}", UInt16(51)), ("n", 45), ("s", 1), ("e", 14), ("i", 34), ("o", 31), (" ", 49)])
    func holdingAKeyDownDoesNotRepeatEdits(characters: String, keyCode: UInt16) throws {
        model.seek(to: 1)
        model.splitSelectedSegment()
        model.seek(to: 1.5)
        let segments = model.segments
        #expect(model.handleKey(try #require(keyEvent(characters, keyCode: keyCode, isARepeat: true))))
        #expect(model.segments == segments)
        #expect(model.player.timeControlStatus == .paused)
        #expect(beepCount == 0)
    }

    @Test func holdingAnArrowKeyKeepsStepping() throws {
        model.seek(to: 0)
        #expect(model.handleKey(try #require(keyEvent("", keyCode: 124, isARepeat: true))))
        #expect(isApproximately(model.currentTime, frame, tolerance: 0.0001))
    }

    /// Such as Globe-E, which shows the emoji.
    @Test(arguments: [("i", 34), ("o", 31), ("n", 45), ("s", 1), ("e", 14),
                      ("[", 33), ("]", 30), (" ", 49)] as [(String, UInt16)])
    func keysWithTheGlobeKeyAreLeftToTheSystem(character: String, keyCode: UInt16) throws {
        model.seek(to: 1)
        let segments = model.segments
        #expect(!model.handleKey(try #require(keyEvent(character, keyCode: keyCode, modifiers: .function))))
        #expect(model.segments == segments)
        #expect(model.currentTime == 1)
        #expect(model.player.timeControlStatus == .paused)
    }

    /// The system adds the same modifier to these keys itself: arrows, Home, End and Forward Delete.
    @Test(arguments: [("\u{F700}", 126), ("\u{F701}", 125), ("\u{F702}", 123), ("\u{F703}", 124),
                      ("\u{F729}", 115), ("\u{F72B}", 119), ("\u{F728}", 117)] as [(String, UInt16)])
    func specialKeysWorkWithTheFunctionModifier(character: String, keyCode: UInt16) throws {
        #expect(model.handleKey(try #require(keyEvent(character, keyCode: keyCode, modifiers: .function))))
    }

    /// German keyboards type brackets with Option.
    @Test func bracketsTypedWithOptionJumpToTheEdges() throws {
        model.seek(to: 1)
        #expect(model.handleKey(try #require(keyEvent("]", keyCode: 22, modifiers: .option, ignoringModifiers: "6"))))
        #expect(model.currentTime == model.duration)
        #expect(model.handleKey(try #require(keyEvent("[", keyCode: 23, modifiers: .option, ignoringModifiers: "5"))))
        #expect(model.currentTime == 0)
    }

    /// The key that types `character` in a layout: by default, the Latin one of this Mac.
    private func keyCode(for character: String, in layout: TISInputSource? = KeyboardLayout.latin,
                         keyboard: UInt32 = KeyboardLayout.thisKeyboard) throws -> UInt16 {
        try #require((0..<128).first {
            KeyboardLayout.characters(in: layout, keyCode: $0, keyboard: keyboard) == character
        })
    }

    /// The characters are those of the Russian layout and Japanese kana.
    @Test(arguments: [("ш", "щ"), ("に", "ら")])
    func lettersWorkInNonLatinLayouts(i: String, o: String) throws {
        model.seek(to: 0.5)
        #expect(model.handleKey(try #require(keyEvent(i, keyCode: try keyCode(for: "i")))))
        model.seek(to: 1.5)
        #expect(model.handleKey(try #require(keyEvent(o, keyCode: try keyCode(for: "o")))))
        #expect(isApproximately(model.segments[0].start, 0.5, tolerance: 0.001))
        #expect(isApproximately(model.segments[0].end, 1.5, tolerance: 0.001))

        // With Option they type something else.
        #expect(!model.handleKey(try #require(keyEvent(i, keyCode: try keyCode(for: "i"), modifiers: .option))))
    }

    @Test(arguments: [("х", "ъ"), ("「", "」")])
    func bracketsWorkInNonLatinLayouts(left: String, right: String) throws {
        // The Latin layout of this Mac may have no keys for brackets alone.
        model.seek(to: 1)
        #expect(model.handleKey(try #require(keyEvent(right, keyCode: try keyCode(for: "]", in: KeyboardLayout.us)))))
        #expect(model.currentTime == model.duration)
        #expect(model.handleKey(try #require(keyEvent(left, keyCode: try keyCode(for: "[", in: KeyboardLayout.us)))))
        #expect(model.currentTime == 0)
    }

    /// The key for "+" on a German keyboard would add a segment. In the US layout, it's one for a bracket.
    @Test func onlyLettersAndBracketsAreLookedUpInTheLatinLayout() throws {
        let german = try #require(KeyboardLayout.layout(named: "German"))
        let plus = try #require(keyEvent("ъ", keyCode: try keyCode(for: "+", in: german)))
        #expect(KeyboardLayout.shortcutCharacters(for: plus, latin: german) != "+")
        let comma = try #require(keyEvent("б", keyCode: try keyCode(for: ",", in: german)))
        #expect(KeyboardLayout.shortcutCharacters(for: comma, latin: german) == "б")
        let n = try #require(keyEvent("Т", keyCode: try keyCode(for: "n", in: german), modifiers: .shift))
        #expect(KeyboardLayout.shortcutCharacters(for: n, latin: german) == "N")
    }

    /// In these layouts, the keys for brackets in the US layout type other characters, ASCII or not,
    /// or nothing. German and French have no keys for brackets alone. The keyboards are a US, a European and a
    /// Japanese one.
    @Test(arguments: [("Bulgarian", "US"), ("Sinhala", "US"), ("3SetHangul", "US"), ("GreekPolytonic", "US"),
                      ("Russian", "US"), ("Russian", "German"), ("GreekPolytonic", "German"), ("Bulgarian", "French"),
                      // Dead keys in both.
                      ("GreekPolytonic", "French"), ("GreekPolytonic", "Danish"),
                      // These have the brackets the other way round, as they're written from right to left.
                      ("Hebrew", "US"), ("Hebrew", "German")], [40, 41, 42] as [UInt32])
    func bracketsAreFoundInAnyPairOfLayouts(layouts: (selected: String, latin: String), keyboard: UInt32) throws {
        let (selected, latin) = layouts
        let selectedLayout = try #require(KeyboardLayout.layout(named: selected))
        let latinLayout = try #require(KeyboardLayout.layout(named: latin))
        for bracket in ["[", "]"] {
            let key = try keyCode(for: bracket, in: KeyboardLayout.us, keyboard: keyboard)
            let event = try #require(keyEvent(in: selectedLayout, keyCode: key, keyboard: keyboard))
            #expect(KeyboardLayout.shortcutCharacters(for: event, latin: latinLayout, selected: selectedLayout,
                                                      keyboard: keyboard) == bracket)
        }
    }

    /// The same keys type letters in this Latin layout.
    @Test(arguments: ["Greek", "Hebrew", "2SetHangul"])
    func bracketsWithoutShiftStayBrackets(name: String) throws {
        let layout = try #require(KeyboardLayout.layout(named: name))
        let turkish = try #require(KeyboardLayout.layout(named: "Turkish-Standard"))
        let events = (UInt16(0)..<128).compactMap { keyEvent(in: layout, keyCode: $0, keyboard: 40) }
            .filter { ["[", "]"].contains($0.charactersIgnoringModifiers) }
        try #require(events.count == 2)
        for event in events {
            let found = KeyboardLayout.shortcutCharacters(for: event, latin: turkish, selected: layout, keyboard: 40)
            #expect(["[", "]"].contains(found), "\(event.keyCode): \(found ?? "")")
        }
    }

    /// Some keys for brackets are others than in the US layout, but the brackets aren't the other way round.
    @Test(arguments: [("InuttitutNunavik", 40), ("InuttitutNunavik", 41), ("Greek", 42), ("Hebrew", 42)] as [(String, UInt32)])
    func bracketsOfOtherLayoutsStayWhatTheyAre(name: String, keyboard: UInt32) throws {
        let layout = try #require(KeyboardLayout.layout(named: name))
        let us = try #require(KeyboardLayout.us)
        let events = (UInt16(0)..<128).compactMap { keyEvent(in: layout, keyCode: $0, keyboard: keyboard) }
            .filter { ["[", "]"].contains($0.charactersIgnoringModifiers) }
        try #require(!events.isEmpty)
        for event in events {
            #expect(KeyboardLayout.shortcutCharacters(for: event, latin: us, selected: layout, keyboard: keyboard)
                    == event.charactersIgnoringModifiers, "\(event.keyCode)")
        }
    }

    /// In some non-Latin layouts, letters and brackets need Shift, and are on other keys than in the Latin one.
    @Test(arguments: [("Arabic", "o", "O"), ("Persian", "o", "O"), ("Macedonian", "y", "Y"),
                      // Only letters and brackets are looked up: "+" is a shortcut, too.
                      ("Bulgarian", "-", nil), ("Bulgarian", "=", nil)] as [(String, String, String?)])
    func keysMeanTheSameWithShiftInNonLatinLayouts(name: String, key: String, expected: String?) throws {
        let layout = try #require(KeyboardLayout.layout(named: name))
        let us = try #require(KeyboardLayout.us)
        // A US keyboard: others have some of these signs elsewhere.
        let event = try #require(keyEvent(in: layout, keyCode: keyCode(for: key, in: us, keyboard: 40), modifiers: .shift,
                                          keyboard: 40))
        try #require(event.charactersIgnoringModifiers != expected)
        #expect(KeyboardLayout.shortcutCharacters(for: event, latin: us, selected: layout, keyboard: 40) == expected)
    }

    /// The system doesn't count these as such.
    @Test(arguments: ["JulevSami", "Kabyle-QWERTY", "SouthernSami", "SkoltSami", "Lushootseed"],
          [[], .shift] as [NSEvent.ModifierFlags])
    func lettersOfOtherLatinLayoutsStayWhatTheyAre(name: String, modifiers: NSEvent.ModifierFlags) throws {
        let layout = try #require(KeyboardLayout.layout(named: name))
        let dvorak = try #require(KeyboardLayout.layout(named: "Dvorak"))
        // Not all have each letter.
        let keys = (UInt16(0)..<128).filter {
            ["i", "o", "n", "s", "e"].contains(KeyboardLayout.characters(in: layout, keyCode: $0))
        }
        try #require(!keys.isEmpty)
        for key in keys {
            let event = try #require(keyEvent(in: layout, keyCode: key, modifiers: modifiers))
            #expect(KeyboardLayout.shortcutCharacters(for: event, latin: dvorak, selected: layout)
                    == event.charactersIgnoringModifiers, "\(key)")
        }
    }

    /// It's a shortcut itself. In these Latin layouts, its key may type a bracket or a letter.
    @Test(arguments: [("Russian", "Polish"), ("Serbian", "Dvorak"), ("2SetHangul", "Dvorak"), ("Russian", "US")])
    func aPlusSignIsNotLookedUpInTheLatinLayout(selected: String, latin: String) throws {
        let selectedLayout = try #require(KeyboardLayout.layout(named: selected))
        let latinLayout = try #require(KeyboardLayout.layout(named: latin))
        let events = (UInt16(0)..<128).flatMap { keyCode in
            [[], .shift].compactMap { keyEvent(in: selectedLayout, keyCode: keyCode, modifiers: $0) }
        }.filter { $0.charactersIgnoringModifiers == "+" }
        #expect(!events.isEmpty)
        for event in events {
            #expect(KeyboardLayout.shortcutCharacters(for: event, latin: latinLayout) == "+", "\(event.keyCode)")
        }
    }

    /// Such as "ü" and "+" on a German keyboard, or the French key for accents. That one types nothing,
    /// but the event may still tell the accent.
    @Test(arguments: ["US", "German", "French", "British-PC", "Kurdish-Kurmanji", "Dvorak"],
          [[], .shift, .capsLock, [.shift, .capsLock]] as [NSEvent.ModifierFlags])
    func keysOfLatinLayoutsMeanWhatTheyType(name: String, modifiers: NSEvent.ModifierFlags) throws {
        let layout = try #require(KeyboardLayout.layout(named: name))
        for keyCode in UInt16(0)..<128 {
            for deadKeysTypeNothing in [true, false] {
                let event = try #require(keyEvent(in: layout, keyCode: keyCode, modifiers: modifiers,
                                                  deadKeysTypeNothing: deadKeysTypeNothing))
                #expect(KeyboardLayout.shortcutCharacters(for: event, latin: layout, selected: layout)
                        == event.charactersIgnoringModifiers)
            }
        }
    }

    /// With Shift, "i" types "İ" there, while "I" belongs to the other key, "ı".
    @Test(arguments: ["Turkish", "Turkish-QWERTY-PC", "Azeri"])
    func theTwoTurkishKeysStayApart(name: String) throws {
        let layout = try #require(KeyboardLayout.layout(named: name))
        for modifiers in [[], .shift, .capsLock] as [NSEvent.ModifierFlags] {
            for (key, isShortcut) in [("i", true), ("ı", false)] {
                let event = try #require(try keyEvent(in: layout, keyCode: keyCode(for: key, in: layout),
                                                      modifiers: modifiers))
                let characters = KeyboardLayout.shortcutCharacters(for: event, latin: layout, selected: layout)
                #expect((characters?.lowercased() == "i") == isShortcut, "\(key) with \(modifiers): \(characters ?? "")")

                // The same if they're only looked up there.
                let russian = try #require(KeyboardLayout.layout(named: "Russian"))
                let other = try #require(keyEvent(in: russian, keyCode: event.keyCode, modifiers: modifiers))
                let found = KeyboardLayout.shortcutCharacters(for: other, latin: layout, selected: russian)
                #expect((found?.lowercased() == "i") == isShortcut, "\(key) with \(modifiers) in Russian: \(found ?? "")")
            }
        }
    }

    /// The event for a key while `layout` is selected.
    private func keyEvent(in layout: TISInputSource, keyCode: UInt16,
                          modifiers: NSEvent.ModifierFlags = [], deadKeysTypeNothing: Bool = true,
                          keyboard: UInt32 = KeyboardLayout.thisKeyboard) -> NSEvent? {
        keyEvent(KeyboardLayout.characters(in: layout, keyCode: keyCode, modifiers: modifiers,
                                           deadKeysTypeNothing: deadKeysTypeNothing, keyboard: keyboard) ?? "",
                 keyCode: keyCode, modifiers: modifiers)
    }

    @Test func otherKeysInNonLatinLayoutsAreNotConsumed() throws {
        #expect(!model.handleKey(try #require(keyEvent("й", keyCode: try keyCode(for: "q")))))
    }

    @Test func theFileMenuCanCloseTheWindow() throws {
        let items = try #require(NSApp.mainMenu).items.flatMap { $0.submenu?.items ?? [] }
        let close = items.filter { $0.keyEquivalent == "w" && $0.keyEquivalentModifierMask == .command }
        #expect(close.count == 1)
        #expect(items.contains { $0.keyEquivalent == "e" && $0.keyEquivalentModifierMask == .command })
    }

    @Test func commandShortcutsAreLeftToTheMenu() throws {
        #expect(!model.handleKey(try #require(keyEvent("o", keyCode: 31, modifiers: .command))))
        #expect(!model.handleKey(try #require(keyEvent("e", keyCode: 14, modifiers: .command))))
    }

    @Test func unknownKeysAreNotConsumed() throws {
        #expect(!model.handleKey(try #require(keyEvent("q", keyCode: 12))))
    }

    @Test func keysAreIgnoredWithoutAVideo() throws {
        let empty = EditorModel()
        empty.beep = {}
        #expect(!empty.handleKey(try #require(keyEvent(" ", keyCode: 49))))
    }
}
