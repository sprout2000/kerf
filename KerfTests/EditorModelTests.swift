import AppKit
import AVFoundation
import Foundation
import Testing
@testable import Kerf

@MainActor
final class EditorModelTests {
    let source: URL
    let model = EditorModel()
    private var beepCount = 0

    init() async throws {
        source = try await TestVideo.make(seconds: 2, fps: 30, keyframeInterval: 15)
        model.beep = { [unowned self] in self.beepCount += 1 }
        await model.load(source)
    }

    deinit {
        try? FileManager.default.removeItem(at: source)
    }

    private var frame: Double { 1.0 / model.frameRate }

    private func waitForKeyframes() async throws {
        for _ in 0..<250 where model.isScanningKeyframes {
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        #expect(!model.isScanningKeyframes, "Keyframe scan did not finish in time")
    }

    private func keyEvent(_ characters: String, keyCode: UInt16, modifiers: NSEvent.ModifierFlags = []) -> NSEvent? {
        NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: modifiers,
                         timestamp: 0, windowNumber: 0, context: nil,
                         characters: characters, charactersIgnoringModifiers: characters,
                         isARepeat: false, keyCode: keyCode)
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
        let bogus = FileManager.default.temporaryDirectory.appendingPathComponent("kerf-bogus-\(UUID()).mov")
        try Data("not a movie".utf8).write(to: bogus)
        defer { try? FileManager.default.removeItem(at: bogus) }

        let fresh = EditorModel()
        fresh.beep = {}
        await fresh.load(bogus)
        #expect(fresh.errorMessage != nil)
        #expect(!fresh.hasVideo)
    }

    // MARK: Cut points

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

    @Test func movingEdgesIsClampedToTheVideoAndMinimumLength() {
        let id = model.segments[0].id

        model.moveEdge(of: id, start: -5)
        #expect(model.segments[0].start == 0)

        model.moveEdge(of: id, end: 99)
        #expect(model.segments[0].end == model.duration)

        model.moveEdge(of: id, start: 99)
        #expect(isApproximately(model.segments[0].start, model.duration - frame, tolerance: 0.0001))
    }

    // MARK: Navigation

    @Test func seekingIsClampedToTheVideo() {
        model.seek(to: -1)
        #expect(model.currentTime == 0)
        model.seek(to: 99)
        #expect(model.currentTime == model.duration)
    }

    @Test func steppingMovesByWholeFrames() {
        model.seek(to: 0)
        model.stepFrame(3)
        #expect(isApproximately(model.currentTime, 3 * frame, tolerance: 0.0001))
        model.stepFrame(-1)
        #expect(isApproximately(model.currentTime, 2 * frame, tolerance: 0.0001))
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

    // MARK: Keyboard

    @Test func keyboardShortcutsEditSegments() throws {
        model.seek(to: 0.5)
        #expect(model.handleKey(try #require(keyEvent("i", keyCode: 34))))
        model.seek(to: 1.5)
        #expect(model.handleKey(try #require(keyEvent("o", keyCode: 31))))

        #expect(isApproximately(model.segments[0].start, 0.5, tolerance: 0.001))
        #expect(isApproximately(model.segments[0].end, 1.5, tolerance: 0.001))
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
