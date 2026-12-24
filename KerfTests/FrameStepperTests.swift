import AVFoundation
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
}
