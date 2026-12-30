import SwiftUI

/// Whole-file timeline: keyframe ticks, segments, and the playhead.
/// Click/drag to scrub, drag the handles of the selected segment to trim it.
struct CutTimeline: View {
    @EnvironmentObject private var model: EditorModel
    @ObservedObject var playhead: Playhead
    /// Resets on its own when the gesture ends or is cancelled.
    @GestureState private var drag: DragKind?
    /// The segment to select if the gesture ends as a click. Cleared once it's a drag, and kept
    /// past the gesture state's reset, for `onEnded`.
    @State private var clickTarget: Segment.ID?
    /// Where the gesture began. Another video that took long to open can replace the first one meanwhile.
    /// Nil once a message has opened: closing it with the keyboard doesn't resume the drag.
    @State private var draggedSession: Int?

    private enum DragKind {
        case scrub
        case edge(EdgeDrag, of: Segment.ID)
    }

    struct EdgeDrag {
        /// The edge being trimmed: the nearest one or, if the handles overlap, the one on the
        /// side the drag first moves to, unless it is already at that end of the video.
        private(set) var edge: Edge
        private(set) var handlesOverlap = false
        /// The segment's edges and the time under the pointer when the drag began. The pointer
        /// may be slightly off the handle's centre, which must not move the edge.
        let start: Double
        let end: Double
        let startPointerTime: Double
        /// The length of the video.
        let duration: Double
        /// How long a point is on the timeline.
        var pointLength: Double = 0
        private(set) var isMoving = false

        var edgeTime: Double { edge == .start ? start : end }

        /// Where to move the edge, or nil until the pointer has moved sideways enough to trim.
        mutating func newTime(pointerTime: Double, translation: CGFloat) -> Double? {
            if !isMoving, abs(translation) >= CutTimeline.clickDistance {
                isMoving = true
                // Drag outwards, as there is hardly any room to make the segment shorter.
                // At the end of the video there is no outwards, or too little to see, so the other edge moves.
                if handlesOverlap {
                    edge = translation < 0 ? (start > pointLength ? .start : .end)
                        : (duration - end > pointLength ? .end : .start)
                }
            }
            return isMoving ? pointerTime + (edgeTime - startPointerTime) : nil
        }
    }

    /// Where times are on a timeline of this width, for drawing as well as for clicks and VoiceOver.
    private struct Scale {
        static let inset: CGFloat = 10
        let width: CGFloat
        /// The length of the video.
        let duration: Double

        var bandWidth: CGFloat { width - Self.inset * 2 }
        var bandEnd: CGFloat { width - Self.inset }
        /// How long a point is.
        var pointLength: Double { duration / Double(max(1, bandWidth)) }

        func position(of time: Double) -> CGFloat {
            Self.inset + CGFloat(time / max(duration, 0.000_1)) * bandWidth
        }

        /// Goes past the ends of the video, so that an edge grabbed off-centre can still reach them.
        func unclampedTime(at x: CGFloat) -> Double {
            Double((x - Self.inset) / max(1, bandWidth)) * duration
        }
    }

    private nonisolated static let handleWidth: CGFloat = 5
    private static let handleHitWidth: CGFloat = 7
    /// Moving less than this is a click.
    private nonisolated static let clickDistance: CGFloat = 3
    /// Segments are at least this wide to clicks, however short they are.
    private static let minimumClickWidth: CGFloat = 8
    /// So that they can be seen beside the outline of a segment.
    static let minimumHatchedWidth: CGFloat = 4
    /// Top of the segment band. The ruler above it holds the keyframe ticks and playhead grip.
    private static let bandTop: CGFloat = 14
    /// Below the band. For VoiceOver, hatched parts are there.
    private static let bandBottomMargin: CGFloat = 4

    var body: some View {
        GeometryReader { geo in
            let width = geo.size.width
            let duration = model.duration
            let segments = model.segments
            let selectedID = model.selectedSegmentID
            let keyframes = model.keyframes
            let hatchedRanges = model.missingRanges.map { (range: $0, isDamaged: false) }
                + model.damagedRanges.map { (range: $0, isDamaged: true) }
            let current = playhead.time

            Canvas { ctx, size in
                guard duration > 0 else { return }
                let scale = Scale(width: size.width, duration: duration)
                func x(_ t: Double) -> CGFloat { scale.position(of: t) }

                // Track background
                let band = CGRect(x: Scale.inset, y: Self.bandTop, width: scale.bandWidth,
                                  height: size.height - Self.bandTop - Self.bandBottomMargin)
                ctx.fill(Path(roundedRect: band, cornerRadius: 6), with: .color(Color.primary.opacity(0.08)))

                // Keyframe ticks
                var ticks = Path()
                var lastX: CGFloat = -10
                for k in keyframes {
                    let kx = x(k)
                    if kx - lastX < 1.5 { continue }
                    lastX = kx
                    ticks.move(to: CGPoint(x: kx, y: 3))
                    ticks.addLine(to: CGPoint(x: kx, y: 11))
                }
                ctx.stroke(ticks, with: .color(Color.secondary.opacity(0.7)), lineWidth: 1)

                let row = band.insetBy(dx: 0, dy: 4)
                func frame(of segment: Segment) -> CGRect {
                    let span = Self.drawnSpan(from: x(segment.start), to: x(segment.end), atLeast: 2, bandEnd: band.maxX)
                    return CGRect(x: span.startX, y: row.minY, width: span.width, height: row.height)
                }
                func draw(_ segment: Segment) {
                    let isSelected = segment.id == selectedID
                    let rect = frame(of: segment)
                    let path = Path(roundedRect: rect, cornerRadius: 4)
                    let opacity = segment.isEnabled ? (isSelected ? 0.7 : 0.42) : 0.14
                    ctx.fill(path, with: .color(segment.color.opacity(opacity)))
                }
                func drawHandles(of segment: Segment) {
                    let rect = frame(of: segment)
                    ctx.stroke(Path(roundedRect: rect, cornerRadius: 4),
                               with: .color(Color.primary.opacity(0.9)), lineWidth: 1.5)
                    for hx in [rect.minX, rect.maxX] {
                        let handle = CGRect(x: hx - Self.handleWidth / 2, y: rect.midY - 10,
                                            width: Self.handleWidth, height: 20)
                        ctx.fill(Path(roundedRect: handle, cornerRadius: Self.handleWidth / 2), with: .color(Color.primary))
                    }
                }
                segments.filter { $0.id != selectedID }.forEach(draw)
                let spans = segments.map { segment in
                    // Where they really end: very short ones are drawn wider.
                    (color: segment.color, startX: x(segment.start), endX: x(segment.end))
                }
                var seams = Path()
                for seam in Self.seams(between: spans) {
                    seams.move(to: CGPoint(x: seam, y: row.minY))
                    seams.addLine(to: CGPoint(x: seam, y: row.maxY))
                }
                ctx.stroke(seams, with: .color(Color.primary.opacity(0.6)), lineWidth: 1)
                // The selected one is drawn last so it stays on top.
                segments.filter { $0.id == selectedID }.forEach(draw)
                // Over the segments, which may include these parts, but not over the handles.
                for (range, isDamaged) in hatchedRanges {
                    let span = Self.drawnSpan(from: x(range.lowerBound), to: x(range.upperBound),
                                              atLeast: Self.minimumHatchedWidth, bandEnd: band.maxX)
                    let part = CGRect(x: span.startX, y: band.minY, width: span.width, height: band.height)
                    var hatched = ctx
                    hatched.clip(to: Path(roundedRect: band, cornerRadius: 6))
                    hatched.clip(to: Path(part))
                    hatched.stroke(Self.hatching(over: part, isMirrored: isDamaged),
                                   with: .color(Color.primary.opacity(0.5)), lineWidth: 1.5)
                }
                segments.filter { $0.id == selectedID }.forEach(drawHandles)

                // Playhead
                let px = x(current)
                var line = Path()
                line.move(to: CGPoint(x: px, y: 0))
                line.addLine(to: CGPoint(x: px, y: size.height))
                ctx.stroke(line, with: .color(.red), lineWidth: 2)
                var triangle = Path()
                triangle.move(to: CGPoint(x: px - 6, y: 0))
                triangle.addLine(to: CGPoint(x: px + 6, y: 0))
                triangle.addLine(to: CGPoint(x: px, y: 7))
                triangle.closeSubpath()
                ctx.fill(triangle, with: .color(.red))
            }
            .contentShape(Rectangle())
            .gesture(dragGesture(width: width))
            // `onEnded` isn't called when a gesture is cancelled, so clean up when the state
            // resets too. `onEnded` still cleans up itself: a quick click can set and reset
            // the state before the view updates, and then this never fires.
            .onChange(of: drag == nil) { _, ended in
                if ended { finishDrag() }
            }
            .onChange(of: model.canEdit) { _, canEdit in
                if !canEdit { draggedSession = nil }
            }
            .accessibilityLabel("Timeline")
            .accessibilityChildren { accessibilityElements(in: geo.size) }
        }
        .frame(height: 66)
        .help("Click or drag to seek. Drag the handles of the selected segment to trim it.")
    }

    /// Stands in for the drawing, which VoiceOver can't see into. Never shown.
    private func accessibilityElements(in size: CGSize) -> some View {
        let time = playhead.accessibilityTime(isPlaying: model.isPlaying)
        return ZStack(alignment: .topLeading) {
            if model.duration > 0 {
                // On the ruler, so it doesn't overlap the segments.
                Slider(value: Binding(get: { time }, set: { model.scrub(to: $0) }),
                       in: 0...model.duration)
                    .frame(width: size.width, height: Self.bandTop)
                    .accessibilityLabel("Playhead")
                    .accessibilityValue(TimeFormat.spoken(time))
                    .accessibilityAddTraits(.updatesFrequently)
                    // The slider's own steps are a tenth of the video.
                    .accessibilityAdjustableAction { direction in
                        switch direction {
                        case .increment: model.seek(by: 1)
                        case .decrement: model.seek(by: -1)
                        @unknown default: break
                        }
                    }
                ForEach(model.missingRanges, id: \.lowerBound) { missing in
                    hatchedPart(missing, size: size)
                        .accessibilityLabel(Text("Missing part", comment: "VoiceOver label of a part of the timeline that is missing from the video file, such as its frames or sound."))
                }
                ForEach(model.damagedRanges, id: \.lowerBound) { damaged in
                    hatchedPart(damaged, size: size)
                        .accessibilityLabel(Text("Damaged part", comment: "VoiceOver label of a part of the timeline whose frames are damaged in the video file."))
                }
                ForEach(Array(model.segments.enumerated()), id: \.element.id) { index, segment in
                    let span = span(of: segment, width: size.width)
                    // As wide as it is to clicks.
                    let spanWidth = max(Self.minimumClickWidth, span.endX - span.startX)
                    Button { model.selectSegment(segment.id, seek: true) } label: {
                        Rectangle()
                            .frame(width: spanWidth, height: size.height - Self.bandTop - Self.bandBottomMargin)
                    }
                    .buttonStyle(.plain)
                    .offset(x: (span.startX + span.endX - spanWidth) / 2, y: Self.bandTop)
                    .accessibilityLabel("Segment \(index + 1)")
                    .accessibilityValue(Self.spokenRange(of: segment))
                    .accessibilityAddTraits(segment.id == model.selectedSegmentID ? .isSelected : [])
                }
            }
        }
        .frame(width: size.width, height: size.height, alignment: .topLeading)
    }

    /// Wide enough to be seen, also at the end of the video.
    nonisolated static func drawnSpan(from startX: CGFloat, to endX: CGFloat, atLeast minimum: CGFloat,
                                      bandEnd: CGFloat) -> (startX: CGFloat, width: CGFloat) {
        let width = max(minimum, endX - startX)
        return (min(startX, bandEnd - width), width)
    }

    /// What VoiceOver finds of a hatched part.
    private func hatchedPart(_ range: ClosedRange<Double>, size: CGSize) -> some View {
        let scale = scale(width: size.width)
        let span = Self.drawnSpan(from: scale.position(of: range.lowerBound), to: scale.position(of: range.upperBound),
                                  atLeast: Self.minimumHatchedWidth, bandEnd: scale.bandEnd)
        return Rectangle()
            .frame(width: span.width, height: Self.bandBottomMargin)
            // Below the segments, so it doesn't overlap them.
            .offset(x: span.startX, y: size.height - Self.bandBottomMargin)
            .accessibilityElement()
            .accessibilityValue(TimeFormat.spokenRange(from: range.lowerBound, to: range.upperBound))
    }

    private static func spokenRange(of segment: Segment) -> Text {
        guard !segment.isEnabled else { return TimeFormat.spokenRange(from: segment.start, to: segment.end) }
        let start = TimeFormat.spoken(segment.start)
        let end = TimeFormat.spoken(segment.end)
        return Text("\(start) to \(end), excluded from export", comment: "VoiceOver value of a segment that won't be exported: its start and end time.")
    }

    private func scale(width: CGFloat) -> Scale { Scale(width: width, duration: model.duration) }

    /// Where a click moves the playhead. Short segments can be clicked beside where they are, which can
    /// be many seconds away.
    private func clickTime(at x: CGFloat, width: CGFloat) -> Double {
        let time = model.clamped(scale(width: width).unclampedTime(at: x))
        guard let clickTarget, let segment = model.segment(clickTarget) else { return time }
        return min(max(time, segment.start), segment.end)
    }

    /// Where a segment is drawn.
    typealias Span<ID> = (id: ID, startX: CGFloat, endX: CGFloat)

    private func span(of segment: Segment, width: CGFloat) -> Span<Segment.ID> {
        let scale = scale(width: width)
        return (segment.id, scale.position(of: segment.start), scale.position(of: segment.end))
    }

    /// Diagonal lines that cover `rect`, and go a little beyond it. Mirrored for damaged parts: these can be
    /// exported, but missing ones can't. The lines are in the same places for all parts, as short ones can overlap.
    static func hatching(over rect: CGRect, isMirrored: Bool) -> Path {
        var lines = Path()
        let distance: CGFloat = 7
        let first = (rect.minX / distance).rounded(.down) * distance
        for x in stride(from: first, to: rect.maxX + rect.height, by: distance) {
            lines.move(to: CGPoint(x: x, y: isMirrored ? rect.maxY : rect.minY))
            lines.addLine(to: CGPoint(x: x - rect.height, y: isMirrored ? rect.minY : rect.maxY))
        }
        return lines
    }

    /// Where segments of the same color touch and would look like one. New segments get another
    /// color than those around them, but these change when segments are deleted or trimmed.
    static func seams(between spans: [(color: Color, startX: CGFloat, endX: CGFloat)]) -> [CGFloat] {
        var seams: [CGFloat] = []
        for (i, left) in spans.enumerated() {
            // Not with itself, or the wrong way round: some are narrower than a point.
            for (j, right) in spans.enumerated() where i != j && left.startX <= right.startX
                && abs(right.startX - left.endX) < 1 && right.color == left.color {
                seams.append((left.endX + right.startX) / 2)
            }
        }
        return seams
    }

    enum Edge { case start, end }

    /// The edge whose handle is under `point`, if any. The ruler never hits a handle, so the
    /// playhead can be dragged off a segment edge without trimming the segment.
    static func handle(at point: CGPoint, startX: CGFloat, endX: CGFloat) -> Edge? {
        guard point.y >= bandTop else { return nil }
        let dStart = abs(point.x - startX)
        let dEnd = abs(point.x - endX)
        guard min(dStart, dEnd) <= handleHitWidth else { return nil }
        return dStart <= dEnd ? .start : .end
    }

    /// The segment a click at `point` means, given where each one is drawn. Short segments come
    /// first, as they may be covered by a longer one; then the narrowest. If the selected one
    /// looks the same, the click keeps it. Nil on the ruler, where a click only moves the playhead.
    ///
    /// On a handle of the selected segment, a longer one only counts if the handles leave no
    /// other place to click it.
    static func clickedSegment<ID: Equatable>(at point: CGPoint,
                                              in spans: [Span<ID>],
                                              selected: ID?, onHandle: Bool) -> ID? {
        guard point.y >= bandTop else { return nil }
        let x = point.x
        func distance(_ span: Span<ID>) -> CGFloat {
            abs(x - (span.startX + span.endX) / 2)
        }
        let short = spans
            .filter { $0.endX - $0.startX < handleHitWidth * 2 }
            .filter { distance($0) <= max($0.endX - $0.startX, minimumClickWidth) / 2 }
            .min { distance($0) < distance($1) }
        let long = spans
            .filter { $0.startX <= x && x <= $0.endX }
            .min { $0.endX - $0.startX < $1.endX - $1.startX }
        guard let clicked = short ?? long else { return nil }
        if onHandle, short == nil, clicked.id != selected,
           hasRoomOffHandles(clicked, at: point.y, in: spans, selected: selected) { return nil }

        // Very short ones can be that close side by side too; those stay apart.
        let looksSelected = spans.contains {
            $0.id == selected && abs($0.startX - clicked.startX) < 1 && abs($0.endX - clicked.endX) < 1
                && $0.startX < clicked.endX && clicked.startX < $0.endX
        }
        return looksSelected ? selected : clicked.id
    }

    /// Whether `span` can be clicked somewhere off the handles of the selected segment.
    private static func hasRoomOffHandles<ID: Equatable>(_ span: Span<ID>, at y: CGFloat, in spans: [Span<ID>],
                                                         selected: ID?) -> Bool {
        guard let owner = spans.first(where: { $0.id == selected }) else { return true }
        // Tries the actual clicks, a point apart, until there are enough.
        let room = stride(from: span.startX, through: span.endX, by: 1).lazy.filter { x in
            let point = CGPoint(x: x, y: y)
            return handle(at: point, startX: owner.startX, endX: owner.endX) == nil
                && clickedSegment(at: point, in: spans, selected: selected, onHandle: false) == span.id
        }
        let enough = Int(minimumClickWidth)
        return Array(room.prefix(enough)).count == enough
    }

    /// Whether a gesture that moved this far, in any direction, is still a click.
    static func isClick(_ translation: CGSize) -> Bool {
        hypot(translation.width, translation.height) < clickDistance
    }

    private func clickedSegment(at point: CGPoint, width: CGFloat, onHandle: Bool) -> Segment.ID? {
        let spans = model.segments.map { span(of: $0, width: width) }
        return Self.clickedSegment(at: point, in: spans, selected: model.selectedSegmentID, onHandle: onHandle)
    }

    private func beginDrag(at point: CGPoint, width: CGFloat) -> DragKind {
        guard let segment = model.selectedSegment else { return .scrub }
        let (_, startX, endX) = span(of: segment, width: width)
        guard let edge = Self.handle(at: point, startX: startX, endX: endX) else { return .scrub }
        let scale = scale(width: width)
        return .edge(EdgeDrag(edge: edge, handlesOverlap: endX - startX < Self.handleWidth,
                              start: segment.start, end: segment.end,
                              startPointerTime: scale.unclampedTime(at: point.x),
                              duration: model.duration,
                              pointLength: scale.pointLength),
                     of: segment.id)
    }

    /// Not if another video or a message has opened since the gesture began.
    private var canContinueDrag: Bool { draggedSession == model.editingSession && model.canEdit }

    private func dragGesture(width: CGFloat) -> some Gesture {
        DragGesture(minimumDistance: 0)
            .updating($drag) { value, drag, _ in
                if drag == nil {
                    draggedSession = model.canEdit ? model.editingSession : nil
                    let kind = beginDrag(at: value.startLocation, width: width)
                    drag = kind
                    var handleOwner: Segment.ID?
                    if case .edge(_, let id) = kind { handleOwner = id }
                    let clicked = clickedSegment(at: value.startLocation, width: width, onHandle: handleOwner != nil)
                    clickTarget = clicked == handleOwner ? nil : clicked
                }
                guard canContinueDrag else { return }
                // Stays a drag even if the pointer comes back.
                if !Self.isClick(value.translation) { clickTarget = nil }
                guard let kind = drag else { return }
                switch kind {
                case .scrub:
                    model.scrub(to: clickTime(at: value.location.x, width: width))
                case .edge(var edgeDrag, let id):
                    let newTime = edgeDrag.newTime(pointerTime: scale(width: width).unclampedTime(at: value.location.x),
                                                   translation: value.translation.width)
                    drag = .edge(edgeDrag, of: id)
                    guard let t = newTime else {
                        // Until the edge moves, only the playhead moves to it.
                        if clickTarget == nil { model.scrub(to: edgeDrag.edgeTime) }
                        return
                    }
                    switch edgeDrag.edge {
                    case .start: model.moveEdge(of: id, start: t)
                    case .end: model.moveEdge(of: id, end: t)
                    }
                    if let segment = model.segment(id) {
                        model.scrub(to: edgeDrag.edge == .start ? segment.start : segment.end)
                    }
                }
            }
            .onEnded { value in
                // A click (not a drag) selects the segment under it.
                if Self.isClick(value.translation), canContinueDrag {
                    if let clickTarget {
                        model.selectSegment(clickTarget, seek: false)
                        model.scrub(to: clickTime(at: value.location.x, width: width))
                    } else if case .edge(_, let id) = beginDrag(at: value.startLocation, width: width) {
                        // It already is selected, but the list scrolls back to it.
                        model.selectSegment(id, seek: false)
                    }
                }
                clickTarget = nil
                finishDrag()
            }
    }

    private func finishDrag() {
        model.sortSegments()
    }
}
