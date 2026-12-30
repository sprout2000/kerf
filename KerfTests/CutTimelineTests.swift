import AppKit
import AVFoundation
import SwiftUI
import Testing
@testable import Kerf

@MainActor
struct CutTimelineTests {
    @Test func rulerNeverGrabsAHandle() {
        // Right after opening a video, the playhead sits on the segment's start.
        #expect(CutTimeline.handle(at: CGPoint(x: 10, y: 3), startX: 10, endX: 500) == nil)
        #expect(CutTimeline.handle(at: CGPoint(x: 500, y: 13), startX: 10, endX: 500) == nil)
    }

    @Test func bandGrabsTheNearestHandle() {
        #expect(CutTimeline.handle(at: CGPoint(x: 14, y: 40), startX: 10, endX: 500) == .start)
        #expect(CutTimeline.handle(at: CGPoint(x: 496, y: 40), startX: 10, endX: 500) == .end)
        #expect(CutTimeline.handle(at: CGPoint(x: 250, y: 40), startX: 10, endX: 500) == nil)
    }

    @Test func aShakyClickOnAHandleLeavesTheEdgeAlone() {
        var drag = CutTimeline.EdgeDrag(edge: .start, start: 100, end: 200, startPointerTime: 99, duration: 1000)
        #expect(drag.newTime(pointerTime: 99, translation: 0) == nil)
        #expect(drag.newTime(pointerTime: 106, translation: 1) == nil)
        #expect(drag.newTime(pointerTime: 85, translation: -2) == nil)
    }

    @Test func aHandleDragFollowsThePointerEvenBackToItsStart() {
        var drag = CutTimeline.EdgeDrag(edge: .end, start: 0, end: 100, startPointerTime: 99, duration: 1000)
        #expect(drag.newTime(pointerTime: 120, translation: 3) == 121)
        #expect(drag.newTime(pointerTime: 106, translation: 1) == 107)
    }

    /// Whichever half is grabbed, a segment too narrow to tell its handles apart gets longer.
    @Test(arguments: [CutTimeline.Edge.start, .end])
    func overlappingHandlesAreDraggedOutwards(nearest: CutTimeline.Edge) {
        var right = CutTimeline.EdgeDrag(edge: nearest, handlesOverlap: true, start: 100, end: 101, startPointerTime: 100, duration: 1000)
        #expect(right.newTime(pointerTime: 110, translation: 2) == nil)
        #expect(right.edge == nearest)
        #expect(right.newTime(pointerTime: 130, translation: 5) == 131)
        #expect(right.edge == .end)
        // Going back doesn't switch to the other edge.
        #expect(right.newTime(pointerTime: 70, translation: -5) == 71)
        #expect(right.edge == .end)

        var left = CutTimeline.EdgeDrag(edge: nearest, handlesOverlap: true, start: 100, end: 101, startPointerTime: 100, duration: 1000)
        #expect(left.newTime(pointerTime: 70, translation: -5) == 70)
        #expect(left.edge == .start)
    }

    @Test(arguments: [CutTimeline.Edge.start, .end])
    func overlappingHandlesAtAnEndOfTheVideoCanBeDraggedAwayFromIt(nearest: CutTimeline.Edge) {
        var last = CutTimeline.EdgeDrag(edge: nearest, handlesOverlap: true, start: 990, end: 1000,
                                        startPointerTime: 990, duration: 1000)
        #expect(last.newTime(pointerTime: 995, translation: 5) == 995)
        #expect(last.edge == .start)

        var first = CutTimeline.EdgeDrag(edge: nearest, handlesOverlap: true, start: 0, end: 10,
                                         startPointerTime: 10, duration: 1000)
        #expect(first.newTime(pointerTime: 5, translation: -5) == 5)
        #expect(first.edge == .end)
    }

    /// As after setting the end at the last frame of a long video: there is no room to notice.
    @Test func overlappingHandlesNextToAnEndOfTheVideoCanBeDraggedAwayFromIt() {
        var last = CutTimeline.EdgeDrag(edge: .end, handlesOverlap: true, start: 990, end: 999.97,
                                        startPointerTime: 990, duration: 1000, pointLength: 1)
        #expect(last.newTime(pointerTime: 995, translation: 5) == 995)
        #expect(last.edge == .start)

        var first = CutTimeline.EdgeDrag(edge: .start, handlesOverlap: true, start: 0.03, end: 10,
                                         startPointerTime: 10, duration: 1000, pointLength: 1)
        #expect(first.newTime(pointerTime: 5, translation: -5) == 5)
        #expect(first.edge == .end)
    }

    @Test func separateHandlesCanBeDraggedInwards() {
        var drag = CutTimeline.EdgeDrag(edge: .start, start: 100, end: 200, startPointerTime: 100, duration: 1000)
        #expect(drag.newTime(pointerTime: 130, translation: 5) == 130)
        #expect(drag.edge == .start)
    }

    @Test func theControlBarFitsTheSmallestWindow() {
        let available = EditorView.minimumWidth - EditorView.sidebarWidth - 1 - EditorView.controlBarPadding * 2
        let bar = NSHostingController(rootView: ControlBar().environmentObject(EditorModel()))
        let size = bar.sizeThatFits(in: CGSize(width: available, height: 100))
        #expect(size.width <= available, "\(size.width) of \(available)")
    }

    @Test func voiceOverReadsTheTimesOfTheControlBarInWords() async throws {
        let source = try await TestVideo.make(seconds: 3)
        defer { try? FileManager.default.removeItem(at: source) }
        let model = EditorModel()
        await model.load(source)
        model.seek(to: 1.25)

        let (window, view) = makeWindow(showing: ControlBar().environmentObject(model), width: 960, height: 60)
        defer { window.close() }
        view.layoutSubtreeIfNeeded()

        let spoken = accessibilityTexts(in: view)
        #expect(spoken.contains(TimeFormat.spoken(1.25)), "\(spoken)")
        #expect(spoken.contains(TimeFormat.spoken(model.duration)), "\(spoken)")
        #expect(!spoken.contains { $0.contains("00:") }, "\(spoken)")

        // Doesn't talk over the video all the time.
        #expect(model.playhead.accessibilityTime(isPlaying: false) == 1.25)
        #expect(model.playhead.accessibilityTime(isPlaying: true) == 1)
    }

    @Test func theControlBarDoesNotMoveWithTheVolume() throws {
        let suite = "kerf-test-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }
        let model = EditorModel(defaults: defaults)
        let bar = NSHostingController(rootView: ControlBar().fixedSize().environmentObject(model))
        let sizes = [0, 0.1, 0.5, 1].map { level in
            model.playbackVolume.level = level
            bar.view.layoutSubtreeIfNeeded()
            return bar.sizeThatFits(in: CGSize(width: 2000, height: 100))
        }
        #expect(Set(sizes.map(\.width)).count == 1, "\(sizes)")
        #expect(Set(sizes.map(\.height)).count == 1, "\(sizes)")
    }

    @Test func onlyTouchingSegmentsOfTheSameColorHaveASeam() {
        func seams(_ spans: (color: Color, startX: CGFloat, endX: CGFloat)...) -> [CGFloat] {
            CutTimeline.seams(between: spans)
        }
        #expect(seams((.blue, 10, 100), (.blue, 100, 200), (.blue, 200, 300)) == [100, 200])
        // Too close to see a gap.
        #expect(seams((.blue, 10, 100), (.blue, 100.5, 200)) == [100.25])
        #expect(seams((.blue, 10, 100), (.green, 100, 200), (.blue, 200, 300)) == [])
        #expect(seams((.blue, 10, 100), (.blue, 103, 200)) == [])
        // Not next to each other in the list.
        #expect(seams((.blue, 10, 100), (.green, 50, 300), (.blue, 100, 200)) == [100])
        #expect(seams((.blue, 10, 12)) == [])
        // Narrower than a point, as in a long video.
        #expect(seams((.blue, 100, 100.3)) == [])
        #expect(seams((.blue, 100, 100.3), (.blue, 100.3, 200)) == [100.3])
    }

    private func render(_ model: EditorModel) throws -> NSBitmapImageRep {
        let renderer = ImageRenderer(content: CutTimeline(playhead: model.playhead)
            .environmentObject(model).frame(width: 800, height: 66))
        return NSBitmapImageRep(cgImage: try #require(renderer.cgImage))
    }

    /// Deleting the segment between two others and moving an edge can bring the same color together.
    @Test func touchingSegmentsOfTheSameColorCanBeToldApart() async throws {
        let source = try await TestVideo.make(seconds: 2)
        defer { try? FileManager.default.removeItem(at: source) }
        let model = EditorModel()
        try #require(await model.load(source))
        model.segments = [Segment(start: 0, end: model.duration / 2, colorIndex: 0),
                          Segment(start: model.duration / 2, end: model.duration, colorIndex: 0)]
        // The outline of a selected one would show where it ends.
        model.selectedSegmentID = nil

        let image = try render(model)
        func color(at x: Int) throws -> NSColor { try #require(image.colorAt(x: x, y: 40)) }
        let inside = try color(at: 300)
        #expect(try color(at: 500) == inside)
        #expect(try (398...402).contains { try color(at: $0) != inside })
    }

    /// The first one is drawn wider than it is, so that it can be seen.
    @Test func aVeryShortSegmentHasASeamWhereItEnds() async throws {
        let source = try await TestVideo.make(seconds: 2)
        defer { try? FileManager.default.removeItem(at: source) }
        let model = EditorModel()
        try #require(await model.load(source))
        func image(secondColor: Int) throws -> NSBitmapImageRep {
            let (start, end) = (model.duration / 2, model.duration / 2 * 1.001)
            model.segments = [Segment(start: start, end: end, colorIndex: 0),
                              Segment(start: end, end: model.duration, colorIndex: secondColor)]
            model.selectedSegmentID = nil
            return try render(model)
        }
        let (same, other) = (try image(secondColor: 0), try image(secondColor: 1))
        // The seam is more opaque than both segments together.
        func opacity(_ range: ClosedRange<Int>, in image: NSBitmapImageRep) throws -> CGFloat {
            try range.map { try #require(image.colorAt(x: $0, y: 40)).alphaComponent }.max() ?? 0
        }
        let inside = try opacity(500...500, in: same)
        #expect(try opacity(399...402, in: same) > inside + 0.3)
        #expect(try opacity(399...402, in: other) < inside + 0.3)
    }

    private func showTimeline(of model: EditorModel) -> NSWindow {
        let (window, view) = makeWindow(showing: CutTimeline(playhead: model.playhead).environmentObject(model),
                                        width: 800, height: 66)
        window.orderFront(nil)
        view.layoutSubtreeIfNeeded()
        return window
    }

    private func send(_ type: NSEvent.EventType, at location: CGPoint, to window: NSWindow) async throws {
        window.sendEvent(try mouseEvent(type, at: location, in: window))
        try await Task.sleep(for: .milliseconds(50))
    }

    /// It can be clicked beside where it is, which can be many seconds away in a long video.
    @Test(arguments: [CGFloat(397), 403])
    func clickingAVeryShortSegmentStaysWithinIt(x: CGFloat) async throws {
        let source = try await TestVideo.make(seconds: 2)
        defer { try? FileManager.default.removeItem(at: source) }
        let model = EditorModel()
        try #require(await model.load(source))
        let segment = Segment(start: model.duration / 2, end: model.duration / 2 * 1.002, colorIndex: 0)
        model.segments = [segment]
        model.selectedSegmentID = nil
        let window = showTimeline(of: model)
        defer { window.close() }
        try await send(.leftMouseDown, at: CGPoint(x: x, y: 30), to: window)
        try await send(.leftMouseUp, at: CGPoint(x: x, y: 30), to: window)
        #expect(model.selectedSegmentID == segment.id)
        #expect((segment.start...segment.end).contains(model.currentTime), "\(model.currentTime)")
    }

    /// One that took long to open, while the previous one could still be used. Or the same one again.
    @Test(arguments: [CGFloat(60), 30], [false, true])
    func aDragDoesNotGoOnInTheNextVideo(y: CGFloat, isSame: Bool) async throws {
        let first = try await TestVideo.make(seconds: 2)
        let second = isSame ? first : try await TestVideo.make(seconds: 3)
        defer { for url in [first, second] { try? FileManager.default.removeItem(at: url) } }
        let model = EditorModel()
        try #require(await model.load(first))
        let window = showTimeline(of: model)
        defer { window.close() }
        func send(_ type: NSEvent.EventType, x: CGFloat) async throws {
            try await self.send(type, at: CGPoint(x: x, y: y), to: window)
        }
        try await send(.leftMouseDown, x: 400)
        try await send(.leftMouseDragged, x: 420)
        try #require(model.currentTime > 0.9)

        try #require(await model.load(second))
        try #require(model.currentTime == 0)
        try await send(.leftMouseDragged, x: 440)
        #expect(model.currentTime == 0)
        try await send(.leftMouseUp, x: 440)
        #expect(model.currentTime == 0)
        // The next one works again.
        try await send(.leftMouseDown, x: 400)
        try await send(.leftMouseUp, x: 400)
        #expect(model.currentTime > model.duration * 0.45)
    }

    /// One that opens during the drag. It may name segments by their numbers.
    @Test func aDragDoesNotEditBehindAMessage() async throws {
        let source = try await TestVideo.make(seconds: 2)
        defer { try? FileManager.default.removeItem(at: source) }
        let model = EditorModel()
        try #require(await model.load(source))
        model.segments = [Segment(start: 0.5, end: 1, colorIndex: 0)]
        model.selectedSegmentID = model.segments[0].id
        let window = showTimeline(of: model)
        defer { window.close() }
        func send(_ type: NSEvent.EventType, x: CGFloat) async throws {
            try await self.send(type, at: CGPoint(x: x, y: 30), to: window)
        }
        try await send(.leftMouseDown, x: 400)
        try await send(.leftMouseDragged, x: 440)
        let end = model.segments[0].end
        try #require(end > 1.05)

        model.exportResult = .finished([source])
        try await send(.leftMouseDragged, x: 500)
        #expect(model.segments[0].end == end)

        // Nor once it's closed with the keyboard, whether the pointer moved meanwhile or not.
        model.exportResult = nil
        try await send(.leftMouseDragged, x: 550)
        #expect(model.segments[0].end == end)
        try await send(.leftMouseUp, x: 550)
        #expect(model.segments[0].end == end)

        try await send(.leftMouseDown, x: 440)
        try await send(.leftMouseDragged, x: 480)
        let newEnd = model.segments[0].end
        #expect(newEnd > end)
        model.exportResult = .finished([source])
        try await Task.sleep(nanoseconds: 50_000_000)
        model.exportResult = nil
        try await send(.leftMouseDragged, x: 550)
        try await send(.leftMouseUp, x: 550)
        #expect(model.segments[0].end == newEnd)
    }

    /// One that opens while the mouse button is held.
    @Test func aClickDoesNotSelectBehindAMessage() async throws {
        let source = try await TestVideo.make(seconds: 2)
        defer { try? FileManager.default.removeItem(at: source) }
        let model = EditorModel()
        try #require(await model.load(source))
        model.selectedSegmentID = nil
        let window = showTimeline(of: model)
        defer { window.close() }
        let location = CGPoint(x: 400, y: 30)
        try await send(.leftMouseDown, at: location, to: window)
        model.exportResult = .finished([source])
        try await send(.leftMouseUp, at: location, to: window)
        #expect(model.selectedSegmentID == nil)

        // The next one works again.
        model.exportResult = nil
        try await send(.leftMouseDown, at: location, to: window)
        try await send(.leftMouseUp, at: location, to: window)
        #expect(model.selectedSegmentID == model.segments[0].id)
    }

    /// The colors near the top of the segments, between these positions.
    private func colors(_ range: ClosedRange<Int>, in image: NSBitmapImageRep) throws -> Set<NSColor> {
        Set(try range.map { try #require(image.colorAt(x: $0, y: 25)) })
    }

    /// Whether the lines between these positions go to the left on their way down.
    private func linesGoLeft(_ range: ClosedRange<Int>, in image: NSBitmapImageRep) throws -> Bool {
        func row(_ y: Int) throws -> [CGFloat] {
            try range.map { try #require(image.colorAt(x: $0, y: y)).alphaComponent }
        }
        let (upper, lower) = (try row(24), try row(26))
        func match(_ shift: Int) -> CGFloat {
            upper.indices.dropFirst(2).dropLast(2).map { upper[$0] * lower[$0 + shift] }.reduce(0, +)
        }
        return match(-2) > match(2)
    }

    /// Also over a segment, whether it's selected or not.
    @Test(arguments: [false, true])
    func theMissingPartIsHatched(isSelected: Bool) async throws {
        let folder = try TestVideo.makeTemporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let source = try await TestVideo.make(seconds: 2)
        defer { try? FileManager.default.removeItem(at: source) }
        let video = try await TestVideo.exportWithHeaderFirst(AVURLAsset(url: source), in: folder)
        try TestVideo.keepFrames(0.6, of: video)
        let model = EditorModel()
        try #require(await model.load(video))
        try await wait(for: "keyframe scan") { !model.isScanningKeyframes }
        let missing = try #require(model.missingRanges.first)
        if !isSelected { model.selectedSegmentID = nil }

        let image = try render(model)
        let start = 10 + Int(missing.lowerBound / model.duration * 780)
        // Beside the playhead, the edges and the handles.
        #expect(try colors(30...start - 4, in: image).count == 1)
        for x in stride(from: start + 4, to: 770, by: 10) {
            #expect(try colors(x...x + 10, in: image).count > 1, "No line at \(x)")
        }
        #expect(try linesGoLeft(start + 4...760, in: image))
    }

    /// Otherwise they would fill the gaps between each other's lines.
    @Test(arguments: [false, true])
    func theLinesOfOverlappingPartsAreInTheSamePlaces(isMirrored: Bool) {
        func offsets(_ x: CGFloat) -> Set<CGFloat> {
            var starts: Set<CGFloat> = []
            let part = CGRect(x: x, y: 14, width: 4, height: 48)
            CutTimeline.hatching(over: part, isMirrored: isMirrored).forEach { element in
                if case .move(let point) = element { starts.insert(point.x.truncatingRemainder(dividingBy: 7)) }
            }
            return starts
        }
        #expect(offsets(100).count == 1)
        #expect(offsets(100) == offsets(101))
        #expect(offsets(100) == offsets(103.5))
    }

    @Test func aVeryShortSegmentAtTheEndStaysWithinTheVideo() async throws {
        let video = try await TestVideo.make(seconds: 2)
        defer { try? FileManager.default.removeItem(at: video) }
        let model = EditorModel()
        try #require(await model.load(video))
        model.segments = [Segment(start: model.duration * 0.9999, end: model.duration, colorIndex: 0)]
        model.selectedSegmentID = nil
        let image = try render(model)
        func color(_ x: Int) throws -> NSColor { try #require(image.colorAt(x: x, y: 40)) }
        #expect(try color(790) == color(797))
        #expect(try color(791) == color(797))
        #expect(try color(788) != color(780))
    }

    @Test func shortHatchedPartsStayWithinTheVideo() {
        #expect(CutTimeline.drawnSpan(from: 100, to: 300, atLeast: 4, bandEnd: 790) == (100, 200))
        #expect(CutTimeline.drawnSpan(from: 100, to: 100.1, atLeast: 4, bandEnd: 790) == (100, 4))
        #expect(CutTimeline.drawnSpan(from: 789.6, to: 790, atLeast: 4, bandEnd: 790) == (786, 4))
    }

    @Test func theDamagedPartIsHatched() async throws {
        let video = try await TestVideo.make(seconds: 2)
        defer { try? FileManager.default.removeItem(at: video) }
        try await TestVideo.damage(video, 0.5..<1)
        let model = EditorModel()
        try #require(await model.load(video))
        try await wait(for: "keyframe scan") { !model.isScanningKeyframes }
        try #require(model.damagedRanges.count == 1)

        let image = try render(model)
        // It goes from 205 to 400.
        #expect(try colors(30...200, in: image).count == 1)
        for x in stride(from: 210, to: 390, by: 10) {
            #expect(try colors(x...x + 10, in: image).count > 1, "No line at \(x)")
        }
        #expect(try colors(405...760, in: image).count == 1)
        // Unlike missing parts, which can't be exported.
        #expect(try !linesGoLeft(215...385, in: image))
    }

    private func clicked(_ x: CGFloat, _ spans: [(id: String, startX: CGFloat, endX: CGFloat)],
                         y: CGFloat = 40, selected: String? = nil, onHandle: Bool = false) -> String? {
        CutTimeline.clickedSegment(at: CGPoint(x: x, y: y), in: spans, selected: selected, onHandle: onHandle)
    }

    @Test func shortSegmentsCanBeClicked() {
        // Far narrower than a pixel, inside a longer segment.
        let spans = [(id: "long", startX: CGFloat(10), endX: CGFloat(500)), (id: "short", startX: 200, endX: 200.1)]
        #expect(clicked(203, spans) == "short")
        #expect(clicked(197, spans) == "short")
        #expect(clicked(210, spans) == "long")
        #expect(clicked(505, spans) == nil)
    }

    @Test func theNearestOfSeveralShortSegmentsIsClicked() {
        let spans = [(id: "a", startX: CGFloat(100), endX: CGFloat(102)), (id: "b", startX: 105, endX: 107)]
        #expect(clicked(102, spans) == "a")
        #expect(clicked(105, spans) == "b")
    }

    /// Such as after adding a segment right after opening a video.
    @Test(arguments: [CGFloat(500), 14])
    func ofSegmentsWithTheSameRangeTheSelectedOneIsClicked(endX: CGFloat) {
        let spans = [(id: "a", startX: CGFloat(10), endX: endX), (id: "b", startX: 10, endX: endX)]
        #expect(clicked(12, spans, selected: "a") == "a")
        #expect(clicked(12, spans, selected: "b") == "b")
        #expect(clicked(12, spans) == "a")
    }

    /// Less than a pixel apart, such as after trimming one by a few frames.
    @Test(arguments: [CGFloat(500), 14])
    func ofSegmentsThatLookTheSameTheSelectedOneIsClicked(endX: CGFloat) {
        let spans = [(id: "a", startX: CGFloat(10), endX: endX), (id: "b", startX: 10, endX: endX - 0.5)]
        #expect(clicked(11, spans, selected: "a") == "a")
        #expect(clicked(11, spans, selected: "b") == "b")
        #expect(clicked(11, spans + [(id: "c", startX: 10, endX: endX - 2)], selected: "a") == "c")
    }

    /// Two segments of a few seconds in a video of hours.
    @Test(arguments: [false, true])
    func veryShortSegmentsSideBySideCanBothBeClicked(onHandle: Bool) {
        let spans = [(id: "a", startX: CGFloat(100), endX: CGFloat(100.4)), (id: "b", startX: 100.4, endX: 100.8)]
        #expect(clicked(102, spans, selected: "a", onHandle: onHandle) == "b")
        #expect(clicked(98, spans, selected: "b", onHandle: onHandle) == "a")
        #expect(clicked(98, spans, selected: "a", onHandle: onHandle) == "a")
    }

    @Test func theSelectedSegmentDoesNotHideANarrowerOne() {
        let spans = [(id: "long", startX: CGFloat(10), endX: CGFloat(500)), (id: "inner", startX: 100, endX: 200)]
        #expect(clicked(150, spans, selected: "long") == "inner")
    }

    @Test func clicksOnTheRulerSelectNothing() {
        let spans = [(id: "long", startX: CGFloat(10), endX: CGFloat(500)), (id: "short", startX: 200, endX: 201)]
        #expect(clicked(100, spans, y: 13) == nil)
        #expect(clicked(200, spans, y: 3) == nil)
        #expect(clicked(100, spans, y: 14) == "long")
    }

    @Test func movingInAnyDirectionEndsAClick() {
        #expect(CutTimeline.isClick(CGSize(width: 1, height: -2)))
        #expect(!CutTimeline.isClick(CGSize(width: 3, height: 0)))
        #expect(!CutTimeline.isClick(CGSize(width: 0, height: 50)))
        #expect(!CutTimeline.isClick(CGSize(width: 0, height: -3)))
    }

    @Test func aHandleOnlyYieldsToAShortSegment() {
        let selected = (id: "selected", startX: CGFloat(10), endX: CGFloat(200))
        #expect(clicked(203, [selected, (id: "short", startX: 200, endX: 206)],
                        selected: "selected", onHandle: true) == "short")
        #expect(clicked(203, [selected, (id: "long", startX: 200, endX: 400)],
                        selected: "selected", onHandle: true) == nil)
        #expect(clicked(203, [selected, (id: "long", startX: 200, endX: 400)]) == "long")
    }

    @Test func aHandleYieldsToASegmentItsHandlesHide() {
        // The handles of the selected one reach from 93 to 109.
        let selected = (id: "selected", startX: CGFloat(100), endX: CGFloat(102))
        let around = [selected, (id: "around", startX: 94, endX: 108)]
        #expect(clicked(95, around, selected: "selected", onHandle: true) == "around")
        #expect(clicked(107, around, selected: "selected", onHandle: true) == "around")
        #expect(clicked(101, around, selected: "selected", onHandle: true) == "selected")

        // There is room to the right, but a third segment covers it.
        let covered = [selected, (id: "covered", startX: 94, endX: 122), (id: "third", startX: 106, endX: 124)]
        #expect(clicked(95, covered, selected: "selected", onHandle: true) == "covered")

        let wide = [selected, (id: "wide", startX: 94, endX: 118)]
        #expect(clicked(95, wide, selected: "selected", onHandle: true) == nil)
        #expect(clicked(112, wide, selected: "selected") == "wide")
    }

    @Test func aHandleDoesNotYieldToASegmentWithRoomBetweenTheHandles() {
        let selected = (id: "selected", startX: CGFloat(100), endX: CGFloat(200))
        #expect(clicked(104, [selected, (id: "inner", startX: 101, endX: 150)],
                        selected: "selected", onHandle: true) == nil)
        #expect(clicked(104, [selected, (id: "hidden", startX: 95, endX: 111)],
                        selected: "selected", onHandle: true) == "hidden")
    }

    /// VoiceOver sees only what the view exposes, not the drawing.
    @Test func voiceOverCanMoveThePlayheadAndSelectSegments() async throws {
        let source = try await TestVideo.make(seconds: 3, keyframeInterval: 15)
        defer { try? FileManager.default.removeItem(at: source) }
        let model = EditorModel()
        await model.load(source)
        model.seek(to: 1.5)
        model.splitSelectedSegment()
        try #require(model.segments.count == 2)
        model.selectSegment(model.segments[0].id, seek: true)

        let (window, view) = makeWindow(showing: CutTimeline(playhead: model.playhead).environmentObject(model),
                                        width: 800, height: 66)
        defer { window.close() }
        view.layoutSubtreeIfNeeded()

        let elements = accessibilityDescendants(of: view)
        func withRole(_ role: NSAccessibility.Role) -> [NSObject] {
            elements.filter { $0.value(forKey: "accessibilityRole") as? String == role.rawValue }
        }

        let playhead = try #require(withRole(.slider).first)
        #expect(playhead.value(forKey: "accessibilityValueDescription") as? String == TimeFormat.spoken(0))
        _ = playhead.perform(#selector(NSAccessibilityProtocol.accessibilityPerformIncrement))
        #expect(model.currentTime == 1)
        _ = playhead.perform(#selector(NSAccessibilityProtocol.accessibilityPerformDecrement))
        #expect(model.currentTime == 0)

        let segments = withRole(.button)
        try #require(segments.count == 2)
        #expect(segments.map { $0.value(forKey: "isAccessibilitySelected") as? Bool } == [true, false])
        for (element, segment) in zip(segments, model.segments) {
            let range = try #require(element.value(forKey: "accessibilityValue") as? String)
            #expect(range.contains(TimeFormat.spoken(segment.start)))
            #expect(range.contains(TimeFormat.spoken(segment.end)))
        }
        _ = segments[1].perform(#selector(NSAccessibilityProtocol.accessibilityPerformPress))
        #expect(model.selectedSegmentID == model.segments[1].id)
        #expect(model.currentTime == model.segments[1].start)
    }
}
