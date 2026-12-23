import SwiftUI

/// Whole-file timeline: keyframe ticks, segments, and the playhead.
/// Click/drag to scrub, drag the handles of the selected segment to trim it.
struct CutTimeline: View {
    @EnvironmentObject private var model: EditorModel
    /// Resets on its own when the gesture ends or is cancelled.
    @GestureState private var drag: DragKind?
    /// Whether the current gesture began as a scrub. Kept past the gesture state's reset,
    /// so `onEnded` can tell a click from a tiny handle drag.
    @State private var dragBeganAsScrub = false

    private enum DragKind {
        case scrub
        /// `offset` is the edge's time minus the time under the pointer when the drag began,
        /// so grabbing a handle slightly off-centre doesn't move the edge.
        case start(Segment.ID, offset: Double)
        case end(Segment.ID, offset: Double)
    }

    private let inset: CGFloat = 10
    private static let handleHitWidth: CGFloat = 7
    /// Top of the segment band. The ruler above it holds the keyframe ticks and playhead grip.
    private static let bandTop: CGFloat = 14

    var body: some View {
        GeometryReader { geo in
            let width = geo.size.width
            let duration = model.duration
            let segments = model.segments
            let selectedID = model.selectedSegmentID
            let keyframes = model.keyframes
            let current = model.currentTime

            Canvas { ctx, size in
                guard duration > 0 else { return }
                let usable = size.width - inset * 2
                func x(_ t: Double) -> CGFloat { inset + CGFloat(t / duration) * usable }

                // Track background
                let band = CGRect(x: inset, y: Self.bandTop, width: usable,
                                  height: size.height - Self.bandTop - 4)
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

                // Segments (selected one drawn last so it stays on top)
                let ordered = segments.filter { $0.id != selectedID } + segments.filter { $0.id == selectedID }
                for segment in ordered {
                    let isSelected = segment.id == selectedID
                    let rect = CGRect(x: x(segment.start), y: band.minY + 4,
                                      width: max(2, x(segment.end) - x(segment.start)),
                                      height: band.height - 8)
                    let path = Path(roundedRect: rect, cornerRadius: 4)
                    let opacity = segment.isEnabled ? (isSelected ? 0.7 : 0.42) : 0.14
                    ctx.fill(path, with: .color(segment.color.opacity(opacity)))
                    if isSelected {
                        ctx.stroke(path, with: .color(Color.primary.opacity(0.9)), lineWidth: 1.5)
                        for hx in [rect.minX, rect.maxX] {
                            let handle = CGRect(x: hx - 2.5, y: rect.midY - 10, width: 5, height: 20)
                            ctx.fill(Path(roundedRect: handle, cornerRadius: 2.5), with: .color(Color.primary))
                        }
                    }
                }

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
        }
        .frame(height: 66)
        .help("Click or drag to seek. Drag the handles of the selected segment to trim it.")
    }

    private func time(at x: CGFloat, width: CGFloat) -> Double {
        let usable = max(1, width - inset * 2)
        let fraction = min(max(0, Double((x - inset) / usable)), 1)
        return fraction * model.duration
    }

    private func position(of t: Double, width: CGFloat) -> CGFloat {
        inset + CGFloat(t / max(model.duration, 0.000_1)) * (width - inset * 2)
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

    private func beginDrag(at point: CGPoint, width: CGFloat) -> DragKind {
        if let segment = model.selectedSegment {
            let t = time(at: point.x, width: width)
            switch Self.handle(at: point,
                               startX: position(of: segment.start, width: width),
                               endX: position(of: segment.end, width: width)) {
            case .start: return .start(segment.id, offset: segment.start - t)
            case .end: return .end(segment.id, offset: segment.end - t)
            case nil: break
            }
        }
        return .scrub
    }

    private func dragGesture(width: CGFloat) -> some Gesture {
        DragGesture(minimumDistance: 0)
            .updating($drag) { value, drag, _ in
                if drag == nil {
                    let kind = beginDrag(at: value.startLocation, width: width)
                    drag = kind
                    if case .scrub = kind { dragBeganAsScrub = true } else { dragBeganAsScrub = false }
                }
                guard let kind = drag else { return }
                let t = time(at: value.location.x, width: width)
                switch kind {
                case .scrub:
                    model.scrub(to: t)
                case .start(let id, let offset):
                    model.moveEdge(of: id, start: t + offset)
                    model.scrub(to: model.segment(id)?.start ?? t)
                case .end(let id, let offset):
                    model.moveEdge(of: id, end: t + offset)
                    model.scrub(to: model.segment(id)?.end ?? t)
                }
            }
            .onEnded { value in
                // A click (not a drag) away from the handles selects the segment under it.
                if abs(value.translation.width) < 3, dragBeganAsScrub {
                    model.selectSegment(at: time(at: value.location.x, width: width))
                }
                finishDrag()
            }
    }

    private func finishDrag() {
        model.finishEdgeDrag()
        model.endScrub()
    }
}
