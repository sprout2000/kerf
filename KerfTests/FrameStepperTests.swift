@preconcurrency import AVFoundation
import Foundation
import Testing
@testable import Kerf

/// Steps through whole videos and compares each stop with the frames a reader shows.
@MainActor
final class FrameStepperTests {
    let source: URL
    let folder: URL

    /// Frame lengths vary from 1/60 to 1/10 s, and frames are stored out of order.
    init() async throws {
        var times: [Int64] = [0]
        for i in 0..<59 { times.append(times[i] + [10, 20, 60, 20, 35][i % 5]) }
        source = try await TestVideo.make(seconds: Double(times[59] + 35) / 600, frameTimes: times)
        folder = try TestVideo.makeTemporaryFolder()
    }

    deinit {
        try? FileManager.default.removeItem(at: source)
        try? FileManager.default.removeItem(at: folder)
    }

    private func shownFrames(of url: URL) async throws -> [Double] {
        let asset = AVURLAsset(url: url)
        let track = try #require(try await asset.loadTracks(withMediaType: .video).first)
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: nil)
        reader.add(output)
        try #require(reader.startReading())
        var times: [Double] = []
        while let sample = output.copyNextSampleBuffer() {
            let isHidden = sample.sampleAttachments.first?[.doNotDisplay] as? Bool ?? false
            if CMSampleBufferGetNumSamples(sample) > 0, !isHidden {
                times.append(sample.outputPresentationTimeStamp.seconds)
            }
        }
        return times.sorted()
    }

    /// H.264 frames contain their number, so those of a still picture differ even if they are as large.
    @Test func onlyDataWithoutNumbersTellsWhetherPicturesDiffer() async throws {
        let uncompressed = folder.appendingPathComponent("uncompressed.mov")
        try await TestVideo.write(TestVideo.uncompressedSamples(count: 3), to: uncompressed)
        for (video, expected) in [(uncompressed, true), (source, false)] {
            let asset = AVURLAsset(url: video)
            let track = try #require(try await asset.loadTracks(withMediaType: .video).first)
            let stepper = try await FrameStepper.Source(track, duration: asset.load(.duration)).frames()
            #expect(stepper.dataOnlyDependsOnPicture(at: .zero) == expected)
            withExtendedLifetime(asset) {}
        }
    }

    private func expectSteppingVisitsEveryFrame(of url: URL) async throws {
        let frames = try await shownFrames(of: url)
        try #require(frames.count > 20)
        let model = EditorModel()
        model.beep = {}
        await model.load(url)
        let stops = frames + [model.duration]

        var forward = [model.currentTime]
        for _ in frames { model.stepFrame(1); forward.append(model.currentTime) }
        var backward = [model.currentTime]
        for _ in frames { model.stepFrame(-1); backward.append(model.currentTime) }

        #expect(zip(forward, stops).allSatisfy { isApproximately($0, $1, tolerance: 0.0001) },
                "\(forward), expected \(stops)")
        #expect(zip(backward.reversed(), stops).allSatisfy { isApproximately($0, $1, tolerance: 0.0001) },
                "\(Array(backward.reversed())), expected \(stops)")
    }

    @Test func variableFrameRate() async throws {
        try await expectSteppingVisitsEveryFrame(of: source)
    }

    /// Frames shorter than the average still make a segment.
    @Test func everyFrameCanBeASegment() async throws {
        let model = EditorModel()
        var beeps = 0
        model.beep = { beeps += 1 }
        await model.load(source)
        let frames = try await shownFrames(of: source)
        for (start, end) in zip(frames, frames.dropFirst()) {
            model.segments = [Segment(start: 0, end: model.duration, colorIndex: 0)]
            let id = model.segments[0].id
            model.selectedSegmentID = id
            model.seek(to: start)
            model.setStart()
            model.seek(to: end)
            model.setEnd()
            #expect(isApproximately(model.segments[0].duration, end - start, tolerance: 0.0001), "\(start)")

            // Dragging the edges stops at one frame too, or at an average one if that's shorter.
            let shortest = min(end - start, 1 / model.frameRate)
            model.moveEdge(of: id, end: model.duration)
            model.moveEdge(of: id, end: 0)
            #expect(isApproximately(model.segments[0].end, start + shortest, tolerance: 0.0001))
            model.moveEdge(of: id, end: end)
            model.moveEdge(of: id, start: 0)
            model.moveEdge(of: id, start: model.duration)
            #expect(isApproximately(model.segments[0].start, end - shortest, tolerance: 0.0001))
        }
        #expect(beeps == 0)
    }

    /// In screen recordings, a frame stays until something changes.
    @Test func aLongStillFrameCanBeCut() async throws {
        // One frame lasts from 0.5 to 1.8 s.
        var times = Array(stride(from: Int64(0), through: 300, by: 20))
        times += Array(stride(from: Int64(1080), to: 1320, by: 20))
        let still = try await TestVideo.make(seconds: 2.2, frameTimes: times)
        defer { try? FileManager.default.removeItem(at: still) }
        let model = EditorModel()
        var beeps = 0
        model.beep = { beeps += 1 }
        await model.load(still)

        model.seek(to: 0.8)
        model.setStart()
        model.seek(to: 1.5)
        model.setEnd()
        model.seek(to: 1.2)
        model.splitSelectedSegment()
        #expect(beeps == 0)
        #expect(model.segments.map(\.start) == [0.8, 1.2])
        #expect(model.segments.map(\.end) == [1.2, 1.5])

        let id = model.segments[0].id
        model.moveEdge(of: id, end: 1)
        model.moveEdge(of: id, start: 0.9)
        #expect(model.segments[0].start == 0.9)
        #expect(model.segments[0].end == 1)
    }

    /// The second edit starts in the middle of a frame.
    @Test func severalEdits() async throws {
        let output = folder.appendingPathComponent("cut.mov")
        try await Exporter.exportMerged(asset: AVURLAsset(url: source), ranges: [range(0.7, 1.5), range(0.2, 0.9)],
                                        to: output, fileType: .mov) { _ in }
        try await expectSteppingVisitsEveryFrame(of: output)
    }

    /// The app would freeze on a disk that stops responding, as frames are looked up on the main thread.
    @Test(arguments: ["mov", "ts"])
    func framesAreFoundWithoutReadingTheFile(pathExtension: String) async throws {
        let video = pathExtension == "ts" ? try await TestVideo.makeTransportStream(from: source, in: folder) : source
        func loadTrack() async throws -> FrameStepper.Source {
            let asset = AVURLAsset(url: video, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
            let track = try #require(try await asset.loadTracks(withMediaType: .video).first)
            return try await FrameStepper.Source(track, duration: asset.load(.duration))
        }
        func stops(_ track: FrameStepper.Source) -> [CMTime?] {
            let stepper = track.frames()
            return [stepper.firstFrame] + (0..<60).map { stepper.time(from: .zero, by: $0) }
        }
        let expected = try await stops(loadTrack())
        #expect(Set(expected.compactMap { $0?.seconds }).count == 60)
        // Not asked for any frames yet.
        let loaded = try await loadTrack()

        // Whatever is read from now on is wrong.
        let size = try Data(contentsOf: video).count
        let file = try FileHandle(forWritingTo: video)
        try file.write(contentsOf: Data(count: size))
        try file.close()
        await #expect(throws: (any Error).self) { _ = try await AVURLAsset(url: video).load(.tracks) }

        #expect(stops(loaded) == expected)
    }
}

/// Edits that a recorded video doesn't have, put together from a 30 fps video of two seconds.
@MainActor
final class FrameStepperEditTests {
    let video: URL

    init() async throws { video = try await TestVideo.make(seconds: 2) }
    deinit { try? FileManager.default.removeItem(at: video) }

    private func seconds(_ value: Double) -> CMTime { CMTime(seconds: value, preferredTimescale: 600) }

    private func withStepper(edits: [(source: CMTimeRange, target: CMTimeRange)], duration: CMTime,
                             timescale: CMTimeScale = 90_000,
                             _ body: (FrameStepper) throws -> Void) async throws {
        let asset = AVURLAsset(url: video)
        let track = try #require(try await asset.loadTracks(withMediaType: .video).first)
        let segments = edits.map {
            AVCompositionTrackSegment(url: video, trackID: track.trackID,
                                      sourceTimeRange: $0.source, targetTimeRange: $0.target)
        }
        // The track doesn't keep its asset alive.
        try withExtendedLifetime(asset) {
            try body(FrameStepper(track: track, segments: segments, duration: duration,
                                  frameRate: 30, timescale: timescale))
        }
    }

    private func expectStep(_ stepper: FrameStepper, from start: CMTime, by count: Int, to end: Double,
                            sourceLocation: SourceLocation = #_sourceLocation) {
        let time = stepper.time(from: start, by: count).seconds
        #expect(isApproximately(time, end, tolerance: 0.0001), "\(time), expected \(end)",
                sourceLocation: sourceLocation)
    }

    /// Going through the edits in between could take long if they show something else.
    @Test func keyframesAreFoundInOtherEditsThatGoOnRightThere() async throws {
        let keyframed = try await TestVideo.make(seconds: 3, keyframeInterval: 30)
        defer { try? FileManager.default.removeItem(at: keyframed) }
        let asset = AVURLAsset(url: keyframed)
        let track = try #require(try await asset.loadTracks(withMediaType: .video).first)
        func stepper(_ edits: [(source: CMTimeRange, target: CMTimeRange)]) -> FrameStepper {
            let segments = edits.map {
                AVCompositionTrackSegment(url: keyframed, trackID: track.trackID, sourceTimeRange: $0.source,
                                          targetTimeRange: $0.target)
            }
            return FrameStepper(track: track, segments: segments, duration: seconds(10), frameRate: 30, timescale: 90_000)
        }
        // Slower from 1.5 to 1.8 s, with keyframes at 0, 1, and 2 s.
        let slower = stepper([(range(0, 1.5), range(0, 1.5)), (range(1.5, 1.8), range(1.5, 2.1)),
                              (range(1.8, 3), range(2.1, 3.3))])
        for time in [1.2, 1.7, 2.2] {
            let found = try #require(slower.framesSinceKeyframe(at: seconds(time)))
            #expect(isApproximately(found.keyframe.seconds, 1, tolerance: 0.001), "\(time)")
            let next = try #require(slower.nextKeyframe(after: seconds(time)))
            #expect(isApproximately(next.seconds, 2.3, tolerance: 0.001), "\(time)")
        }
        #expect(slower.framesSinceKeyframe(at: seconds(1.2))?.count == 6)
        #expect(slower.nextKeyframe(after: seconds(2.5)) == nil)

        // Shows the same part again later.
        let repeated = stepper([(range(0, 3), range(0, 3)), (range(1.5, 1.8), range(3, 3.3)), (range(0, 1), range(3.3, 4.3))])
        #expect(repeated.framesSinceKeyframe(at: seconds(3.1))?.keyframe == seconds(3))
        #expect(repeated.nextKeyframe(after: seconds(3.1)) == seconds(3.3))
        withExtendedLifetime(asset) {}
    }

    /// Such as after the start of an export, however many frames a gap there would hold.
    @Test func theNextFrameIsFoundAfterAGap() async throws {
        let edits = [(source: range(0, 0.5), target: range(0, 0.5)), (source: range(1, 1.5), target: range(0.75, 1.25))]
        try await withStepper(edits: edits, duration: seconds(1.5)) { stepper in
            #expect(stepper.firstTimeWithFrame(from: .zero) == .zero)
            // In the middle of a frame.
            #expect(stepper.firstTimeWithFrame(from: seconds(0.25)) == seconds(0.25))
            for time in [0.5, 0.6, 0.74, 0.75] {
                #expect(stepper.firstTimeWithFrame(from: seconds(time)) == seconds(0.75), "\(time)")
            }
            #expect(stepper.firstTimeWithFrame(from: seconds(1.25)) == nil)
        }
    }

    /// The frame at 1 s is held for a second.
    @Test func aFreezeFrameIsOneFrame() async throws {
        let edits = [(source: range(0, 1), target: range(0, 1)),
                     (source: range(1, 1), target: range(1, 2)),
                     (source: range(1, 1.5), target: range(2, 2.5))]
        let stops = (0...30).map { Double($0) / 30 } + (0...15).map { 2 + Double($0) / 30 }
        try await withStepper(edits: edits, duration: seconds(2.5)) { stepper in
            let forward = stops.indices.map { stepper.time(from: .zero, by: $0).seconds }
            let backward = stops.indices.reversed().map { stepper.time(from: seconds(2.5), by: -$0).seconds }
            for walk in [forward, backward] {
                #expect(zip(walk, stops).allSatisfy { isApproximately($0, $1, tolerance: 0.0001) },
                        "\(walk), expected \(stops)")
            }
            #expect(isApproximately(stepper.frameDuration(at: seconds(1.5)).seconds, 1, tolerance: 0.0001))
        }
        // Audio goes on after the freeze frame.
        try await withStepper(edits: Array(edits.prefix(2)), duration: seconds(3)) { stepper in
            #expect(stepper.timeWithFrame(near: seconds(2.5)) == seconds(1))
        }
    }

    /// Audio goes on after the video, whose end isn't a whole number of ticks.
    @Test(arguments: [CMTimeValue(1033), 1067])
    func steppingBackFromTheEndOfAShorterVideoTrack(end: CMTimeValue) async throws {
        let end = CMTime(value: end, timescale: 1000)
        let edit = CMTimeRange(start: .zero, end: end)
        try await withStepper(edits: [(edit, edit)], duration: seconds(2), timescale: 76_800) { stepper in
            // As `EditorModel.mediaTime` rounds it: down for one of them, up for the other.
            let rounded = CMTimeConvertScale(end, timescale: 76_800, method: .roundHalfAwayFromZero)
            let lastFrame = (end.seconds * 30).rounded(.down) / 30
            expectStep(stepper, from: rounded, by: -1, to: lastFrame)
            // Further on, there are no frames to step to.
            expectStep(stepper, from: end + seconds(0.5), by: -1, to: end.seconds + 0.5 - 1.0 / 30)
        }
    }

    /// The duration in the file is a little shorter than the video track, also at half the speed.
    @Test(arguments: [1.0, 2])
    func steppingBackFromTheEndOfALongerVideoTrack(slowdown: Double) async throws {
        let edits = [(source: range(0, 2), target: range(0, 2 * slowdown))]
        let end = CMTime(value: CMTimeValue(1990 * slowdown), timescale: 1000)
        let lastFrame = 59 * slowdown / 30
        try await withStepper(edits: edits, duration: end, timescale: 76_800) { stepper in
            // As `EditorModel.mediaTime` rounds it.
            for time in [end, CMTimeConvertScale(end, timescale: 76_800, method: .roundTowardZero)] {
                expectStep(stepper, from: time, by: -1, to: lastFrame)
                expectStep(stepper, from: time, by: -2, to: 58 * slowdown / 30)
            }
            #expect(isApproximately(stepper.frameDuration(at: end).seconds, end.seconds - lastFrame,
                                    tolerance: 0.0001))
            #expect(isApproximately(stepper.timeWithFrame(near: end).seconds, lastFrame, tolerance: 0.0001))
        }
        // The last frame would start right at the end, so it's never shown.
        let lastStart = CMTime(seconds: lastFrame, preferredTimescale: 90_000)
        try await withStepper(edits: edits, duration: lastStart) { stepper in
            expectStep(stepper, from: lastStart, by: -1, to: 58 * slowdown / 30)
        }
    }

    /// The frame at 1 s is held until the end, which comes before the end of the track.
    @Test func steppingBackFromTheEndOfALongerFreezeFrame() async throws {
        let edits = [(source: range(0, 1), target: range(0, 1)), (source: range(1, 1), target: range(1, 2))]
        let end = CMTime(value: 1990, timescale: 1000)
        try await withStepper(edits: edits, duration: end) { stepper in
            expectStep(stepper, from: end, by: -1, to: 1)
            expectStep(stepper, from: end, by: -2, to: 29.0 / 30)
            expectStep(stepper, from: seconds(1), by: 1, to: 1.99)
            #expect(stepper.timeWithFrame(near: end) == seconds(1))
        }
    }

    /// The last edit starts one or two ticks before the end.
    @Test(arguments: [CMTimeValue(90_001), 90_002])
    func steppingBackOverAnEditRightAtTheEnd(end: CMTimeValue) async throws {
        let edits = [(source: range(0, 1), target: range(0, 1)), (source: range(1, 2), target: range(1, 2))]
        let end = CMTime(value: end, timescale: 90_000)
        try await withStepper(edits: edits, duration: end) { stepper in
            // Whether or not the edit's only frame counts, stepping doesn't get stuck on it.
            let times = (1...4).map { stepper.time(from: end, by: -$0).seconds }
            #expect(zip(times, times.dropFirst()).allSatisfy { $0 - $1 > 0.03 }, "\(times)")
        }
    }

    /// In ticks of 1/90000 s. A frame lasts for 3000 of them.
    private func ticks(_ start: CMTimeValue, _ end: CMTimeValue) -> CMTimeRange {
        CMTimeRange(start: CMTime(value: start, timescale: 90_000), end: CMTime(value: end, timescale: 90_000))
    }

    private func stops(from start: CMTimeValue, by counts: [Int], in stepper: FrameStepper) -> [CMTimeValue] {
        counts.map {
            CMTimeConvertScale(stepper.time(from: CMTime(value: start, timescale: 90_000), by: $0),
                               timescale: 90_000, method: .roundHalfAwayFromZero).value
        }
    }

    private func stopsGoingBack(from start: CMTimeValue, count: Int, in stepper: FrameStepper) -> [CMTimeValue] {
        stops(from: start, by: (1...count).map { -$0 }, in: stepper)
    }

    private func stopsGoingForward(from start: CMTimeValue, count: Int, in stepper: FrameStepper) -> [CMTimeValue] {
        stops(from: start, by: Array(1...count), in: stepper)
    }

    /// The second edit shows a tick of the frame before the first whole one.
    @Test func steppingBackOverAnEditThatStartsRightBeforeAFrame() async throws {
        let edits = [(source: ticks(0, 29_999), target: ticks(0, 29_999)),
                     (source: ticks(59_999, 90_000), target: ticks(29_999, 60_000))]
        try await withStepper(edits: edits, duration: CMTime(value: 60_000, timescale: 90_000)) { stepper in
            #expect(stopsGoingBack(from: 36_000, count: 4, in: stepper) == [33_000, 30_000, 27_000, 24_000])
            #expect(stopsGoingForward(from: 24_000, count: 4, in: stepper) == [27_000, 30_000, 33_000, 36_000])
            #expect(stopsGoingBack(from: 29_999, count: 1, in: stepper) == [27_000])
            let frame = stepper.frameRange(at: CMTime(value: 27_500, timescale: 90_000))
            #expect(frame == ticks(27_000, 29_999))
        }
    }

    /// The first edit ends with a tick of another frame.
    @Test func steppingBackOverAnEditThatEndsRightAfterAFrameStarts() async throws {
        let edits = [(source: ticks(0, 30_001), target: ticks(0, 30_001)),
                     (source: ticks(60_000, 90_000), target: ticks(30_001, 60_001))]
        try await withStepper(edits: edits, duration: CMTime(value: 60_001, timescale: 90_000)) { stepper in
            #expect(stopsGoingBack(from: 33_001, count: 3, in: stepper) == [30_001, 27_000, 24_000])
            #expect(stopsGoingForward(from: 24_000, count: 3, in: stepper) == [27_000, 30_001, 33_001])
        }
        try await withStepper(edits: Array(edits.prefix(1)),
                              duration: CMTime(value: 30_001, timescale: 90_000)) { stepper in
            #expect(stopsGoingBack(from: 30_001, count: 2, in: stepper) == [27_000, 24_000])
            #expect(stopsGoingBack(from: 30_000, count: 1, in: stepper) == [27_000])
        }
    }

    /// An edit of a single tick isn't a stop of its own.
    @Test func steppingBackOverAnEditOfOneTick() async throws {
        let edits = [(source: ticks(0, 30_000), target: ticks(0, 30_000)),
                     (source: ticks(45_000, 45_001), target: ticks(30_000, 30_001)),
                     (source: ticks(60_000, 90_000), target: ticks(30_001, 60_001))]
        try await withStepper(edits: edits, duration: CMTime(value: 60_001, timescale: 90_000)) { stepper in
            #expect(stopsGoingBack(from: 33_001, count: 3, in: stepper) == [30_001, 27_000, 24_000])
        }
    }

    /// The first edit ends before the first frame of the track.
    @Test func anEditWithoutFramesIsOneStop() async throws {
        let edits = [(source: ticks(-9000, -2000), target: ticks(0, 7000)),
                     (source: ticks(30_000, 60_000), target: ticks(7000, 37_000))]
        try await withStepper(edits: edits, duration: CMTime(value: 37_000, timescale: 90_000)) { stepper in
            #expect(stopsGoingBack(from: 10_000, count: 3, in: stepper) == [7000, 0, 0])
            #expect(stepper.firstFrame == CMTime(value: 7000, timescale: 90_000))
            #expect(stepper.time(from: .zero, by: 1) == CMTime(value: 7000, timescale: 90_000))
        }
    }

    /// The second edit starts 0.1 s before the first frame of the track.
    @Test func steppingBackStopsWhereThePictureEnds() async throws {
        let edits = [(source: range(1, 1.5), target: range(0, 0.5)), (source: range(-0.1, 1), target: range(0.5, 1.6))]
        try await withStepper(edits: edits, duration: seconds(1.6)) { stepper in
            expectStep(stepper, from: seconds(0.6), by: -1, to: 0.5)
            expectStep(stepper, from: seconds(0.6), by: -2, to: 14.0 / 30)
        }
    }

    /// Snapshots of that part show the last frame before it, as in other gaps.
    @Test func anEditCanStartWithoutAPicture() async throws {
        let edits = [(source: range(1, 1.5), target: range(0, 0.5)), (source: range(-0.1, 1), target: range(0.5, 1.6))]
        try await withStepper(edits: edits, duration: seconds(1.6)) { stepper in
            for time in [0.5, 0.55, 0.59] {
                let found = stepper.timeWithFrame(near: seconds(time)).seconds
                #expect(isApproximately(found, 14.0 / 30, tolerance: 0.0001), "\(time): \(found)")
            }
            for time in [0.45, 0.6, 0.61, 1.59] {
                #expect(stepper.timeWithFrame(near: seconds(time)) == seconds(time), "\(time)")
            }
        }
    }

    @Test func thereIsNoAgeBeforeTheFirstFrame() async throws {
        let edits = [(source: range(-0.1, 1), target: range(0, 1.1))]
        try await withStepper(edits: edits, duration: seconds(1.1)) { stepper in
            #expect(stepper.age(ofFrameAt: .zero) == nil)
            #expect(stepper.age(ofFrameAt: seconds(0.1)) == .zero)
            let age = try #require(stepper.age(ofFrameAt: seconds(0.12)))
            #expect(isApproximately(age.seconds, 0.02, tolerance: 0.001))
        }
    }

    /// The edit starts 0.1 s before the first frame.
    @Test func theFirstFrameAfterTheStartIsNotSkipped() async throws {
        let edits = [(source: range(-0.1, 1), target: range(0, 1.1))]
        try await withStepper(edits: edits, duration: seconds(1.1)) { stepper in
            expectStep(stepper, from: .zero, by: 1, to: 0.1)
            expectStep(stepper, from: .zero, by: 2, to: 0.1 + 1.0 / 30)
            expectStep(stepper, from: seconds(0.05), by: 1, to: 0.1)
            expectStep(stepper, from: seconds(0.1), by: -1, to: 0)
            #expect(stepper.firstFrame == seconds(0.1))
        }
    }

    /// Audio starts half a second before the video.
    @Test func steppingBackBeforeTheVideoStarts() async throws {
        let edits = [(source: range(0, 1), target: range(0.5, 1.5))]
        try await withStepper(edits: edits, duration: seconds(1.5)) { stepper in
            expectStep(stepper, from: seconds(0.5), by: -1, to: 0.5 - 1.0 / 30)
            expectStep(stepper, from: seconds(0.3), by: -1, to: 0.3 - 1.0 / 30)
            expectStep(stepper, from: seconds(0.01), by: -1, to: 0)
        }
    }
}
