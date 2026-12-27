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
        HStack(spacing: 12) {
            // Time
            VStack(alignment: .leading, spacing: 2) {
                CurrentTimeLabel(playhead: model.playhead, isPlaying: model.isPlaying)
                    .font(.system(.title3, design: .monospaced).weight(.medium))
                Text("/ " + TimeFormat.string(model.duration))
                    .accessibilityLabel(Text("Duration", comment: "VoiceOver label of the length of the video."))
                    .accessibilityValue(TimeFormat.spoken(model.duration))
                    .font(.system(.caption, design: .monospaced))
                    .foregroundStyle(.secondary)
            }
            .frame(width: 150, alignment: .leading)

            Spacer(minLength: 0)

            // Transport
            HStack(spacing: 4) {
                transportButton("Go to Start", symbol: "backward.end.alt.fill", help: "Go to Start (Home)") {
                    model.seek(to: 0)
                }
                transportButton("Previous Keyframe", symbol: "backward.end.fill", help: "Previous Keyframe (↑)") {
                    model.jumpToKeyframe(forward: false)
                }
                .disabled(model.keyframes.isEmpty)
                transportButton("Previous Frame", symbol: "backward.frame.fill", help: "Previous Frame (←)") {
                    model.stepFrame(-1)
                }
                // The names of these symbols are right: "Play" and "Pause".
                Button { model.togglePlay() } label: {
                    Image(systemName: model.isPlaying ? "pause.fill" : "play.fill")
                        .font(.system(size: 20))
                        .frame(width: 44, height: 32)
                }
                .buttonStyle(.borderless)
                .help("Play / Pause (Space)")
                transportButton("Next Frame", symbol: "forward.frame.fill", help: "Next Frame (→)") {
                    model.stepFrame(1)
                }
                transportButton("Next Keyframe", symbol: "forward.end.fill", help: "Next Keyframe (↓)") {
                    model.jumpToKeyframe(forward: true)
                }
                .disabled(model.keyframes.isEmpty)
                transportButton("Go to End", symbol: "forward.end.alt.fill", help: "Go to End (End)") {
                    model.seek(to: model.duration)
                }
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

                VolumeButton(volume: model.playbackVolume)

                Button { model.saveSnapshot() } label: {
                    Image(systemName: "camera")
                }
                .accessibilityLabel("Save snapshot")
                .help("Save the current frame as an image (⇧⌘S)")

                Button { showsShortcuts.toggle() } label: {
                    Image(systemName: "keyboard")
                }
                .accessibilityLabel("Keyboard Shortcuts")
                .help("Keyboard Shortcuts")
                .popover(isPresented: $showsShortcuts, arrowEdge: .top) {
                    ShortcutsView()
                }
            }
            .controlSize(.large)
        }
    }

    /// VoiceOver reads the title. The symbols have names of their own, but some say the opposite.
    private func transportButton(_ title: LocalizedStringKey, symbol: String, help: LocalizedStringKey,
                                 action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 14))
                .frame(width: 30, height: 30)
        }
        .buttonStyle(.borderless)
        .accessibilityLabel(title)
        .help(help)
    }
}

/// Its size never depends on the time. If it did, each new time would measure the whole window
/// again, which takes most of the CPU time during playback.
private struct CurrentTimeLabel: View {
    @ObservedObject var playhead: Playhead
    let isPlaying: Bool

    var body: some View {
        Text(TimeFormat.string(0))
            .hidden()
            .overlay(alignment: .topLeading) {
                Text(TimeFormat.string(playhead.time)).fixedSize()
                    .accessibilityLabel("Playhead")
                    .accessibilityValue(TimeFormat.spoken(playhead.accessibilityTime(isPlaying: isPlaying)))
            }
    }
}

/// Opens a slider.
private struct VolumeButton: View {
    @ObservedObject var volume: PlaybackVolume
    @State private var showsSlider = false

    var body: some View {
        Button { showsSlider.toggle() } label: {
            // The other symbol is narrower. The bar mustn't move.
            Image(systemName: "speaker.wave.2.fill", variableValue: volume.level)
                .opacity(volume.level > 0 ? 1 : 0)
                .overlay { if volume.level == 0 { Image(systemName: "speaker.slash.fill") } }
        }
        .accessibilityLabel(Text("Volume", comment: "Label of the button and slider for how loud the video plays."))
        .accessibilityValue(Text(volume.level, format: .percent.precision(.fractionLength(0))))
        .help("Playback volume (doesn't affect exports)")
        .popover(isPresented: $showsSlider, arrowEdge: .top) {
            VolumeSlider(volume: volume)
        }
    }
}

struct VolumeSlider: View {
    @ObservedObject var volume: PlaybackVolume

    var body: some View {
        Slider(value: $volume.level, in: 0...1) {
            Text("Volume", comment: "Label of the button and slider for how loud the video plays.")
        } minimumValueLabel: {
            Image(systemName: "speaker.fill").accessibilityHidden(true)
        } maximumValueLabel: {
            Image(systemName: "speaker.wave.3.fill").accessibilityHidden(true)
        }
        .labelsHidden()
        .frame(width: 200)
        .padding(16)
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
