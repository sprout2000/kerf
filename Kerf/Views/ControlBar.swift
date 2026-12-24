import SwiftUI

struct ControlBar: View {
    @EnvironmentObject private var model: EditorModel
    @State private var showsShortcuts = false

    var body: some View {
        // In a narrow window, only icons are shown.
        ViewThatFits(in: .horizontal) {
            bar.labelStyle(.titleAndIcon)
            bar.labelStyle(.iconOnly)
        }
    }

    private var bar: some View {
        HStack(spacing: 16) {
            // Time
            VStack(alignment: .leading, spacing: 2) {
                CurrentTimeLabel(playhead: model.playhead)
                    .font(.system(.title3, design: .monospaced).weight(.medium))
                Text("/ " + TimeFormat.string(model.duration))
                    .font(.system(.caption, design: .monospaced))
                    .foregroundStyle(.secondary)
            }
            .frame(width: 150, alignment: .leading)

            Spacer(minLength: 0)

            // Transport
            HStack(spacing: 4) {
                transportButton("backward.end.alt.fill", help: "Go to Start (Home)") { model.seek(to: 0) }
                transportButton("backward.end.fill", help: "Previous Keyframe (↑)") { model.jumpToKeyframe(forward: false) }
                    .disabled(model.keyframes.isEmpty)
                transportButton("backward.frame.fill", help: "Previous Frame (←)") { model.stepFrame(-1) }
                Button { model.togglePlay() } label: {
                    Image(systemName: model.isPlaying ? "pause.fill" : "play.fill")
                        .font(.system(size: 20))
                        .frame(width: 44, height: 32)
                }
                .buttonStyle(.borderless)
                .help("Play / Pause (Space)")
                transportButton("forward.frame.fill", help: "Next Frame (→)") { model.stepFrame(1) }
                transportButton("forward.end.fill", help: "Next Keyframe (↓)") { model.jumpToKeyframe(forward: true) }
                    .disabled(model.keyframes.isEmpty)
                transportButton("forward.end.alt.fill", help: "Go to End (End)") { model.seek(to: model.duration) }
            }

            Spacer(minLength: 0)

            // Cut controls
            HStack(spacing: 8) {
                Button { model.setStart() } label: {
                    Label("Start", systemImage: "arrow.right.to.line")
                }
                .help("Set the cut start of the selected segment to the playhead (I)")
                Button { model.setEnd() } label: {
                    Label("End", systemImage: "arrow.left.to.line")
                }
                .help("Set the cut end of the selected segment to the playhead (O)")
                .disabled(model.selectedSegment == nil)

                Button { model.saveSnapshot() } label: {
                    Image(systemName: "camera")
                }
                .help("Save the current frame as an image (⇧⌘S)")

                Button { showsShortcuts.toggle() } label: {
                    Image(systemName: "keyboard")
                }
                .help("Keyboard Shortcuts")
                .popover(isPresented: $showsShortcuts, arrowEdge: .top) {
                    ShortcutsView()
                }
            }
            .controlSize(.large)
        }
    }

    private func transportButton(_ symbol: String, help: LocalizedStringKey, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 14))
                .frame(width: 30, height: 30)
        }
        .buttonStyle(.borderless)
        .help(help)
    }
}

/// Its size never depends on the time. If it did, each new time would measure the whole window
/// again, which takes most of the CPU time during playback.
private struct CurrentTimeLabel: View {
    @ObservedObject var playhead: Playhead

    var body: some View {
        Text(TimeFormat.string(0))
            .hidden()
            .overlay {
                GeometryReader { _ in
                    Text(TimeFormat.string(playhead.time)).fixedSize()
                }
            }
    }
}

struct ShortcutsView: View {
    private let rows: [(String, LocalizedStringKey)] = [
        ("Space", "Play / Pause"),
        ("← / →", "Previous / next frame"),
        ("⇧← / ⇧→", "Back / forward 1 second"),
        ("↑ / ↓", "Previous / next keyframe"),
        ("Home / End", "Go to start / end"),
        ("I / O", "Set cut start / end"),
        ("N", "New segment at playhead"),
        ("S", "Split segment at playhead"),
        ("[ / ]", "Go to segment start / end"),
        ("⌫", "Delete segment"),
        ("E", "Include in / exclude from export"),
        ("⌘E", "Export"),
        ("⇧⌘S", "Save snapshot"),
    ]

    var body: some View {
        Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 6) {
            ForEach(rows, id: \.0) { key, title in
                GridRow {
                    Text(verbatim: key)
                        .font(.system(.body, design: .monospaced))
                        .gridColumnAlignment(.trailing)
                    Text(title)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .padding(16)
    }
}
