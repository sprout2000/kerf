import SwiftUI

struct SegmentListView: View {
    @EnvironmentObject private var model: EditorModel

    private var selection: Binding<Segment.ID?> {
        Binding(get: { model.selectedSegmentID },
                set: {
                    // The list keeps the focus behind the progress of an export, and so gets the arrows.
                    guard model.canEdit else { return }
                    model.selectSegment($0, seek: true)
                })
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("Segments")
                    .font(.headline)
                Spacer()
                Button("New segment at playhead", systemImage: "plus") { model.addSegment() }
                    .help("New segment at playhead (N)")
                Button("Split segment at playhead", systemImage: "scissors") { model.splitSelectedSegment() }
                    .help("Split segment at playhead (S)")
                    .disabled(model.selectedSegment == nil)
                Button("Delete segment", systemImage: "minus") { model.deleteSelectedSegment() }
                    .help("Delete segment (⌫)")
                    .disabled(model.selectedSegment == nil)
            }
            // VoiceOver reads the hidden titles.
            .labelStyle(.iconOnly)
            .buttonStyle(.borderless)
            .padding(.horizontal, 14)
            .padding(.vertical, 10)

            Divider()

            if model.segments.isEmpty {
                VStack(spacing: 8) {
                    Text("No segments")
                        .foregroundStyle(.secondary)
                    Text("Press N to add a segment at the playhead.")
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollViewReader { list in
                    List(selection: selection) {
                        ForEach(Array(model.segments.enumerated()), id: \.element.id) { index, segment in
                            SegmentRow(index: index, segment: segment)
                                .tag(segment.id)
                                // Otherwise typing "#" would go to the next row, and move the playhead.
                                .typeSelectEquivalent(Text(verbatim: ""))
                                .contextMenu {
                                    Button("Go to Start") { model.selectSegment(segment.id, seek: true) }
                                    Button("Go to End") { model.jumpToEnd(of: segment.id) }
                                    Divider()
                                    Button {
                                        model.setEnabled(!segment.isEnabled, for: segment.id)
                                    } label: {
                                        if segment.isEnabled {
                                            Text("Exclude from Export")
                                        } else {
                                            Text("Include in Export")
                                        }
                                    }
                                    Button("Delete", role: .destructive) { model.deleteSegment(segment.id) }
                                }
                        }
                    }
                    .listStyle(.inset)
                    // Not of the ID: clicking the selected segment in the timeline scrolls back to it.
                    .onChange(of: model.revealCount) {
                        if let id = model.selectedSegmentID { list.scrollTo(id) }
                    }
                }
            }

            Divider()
            footer
        }
    }

    private func notice(_ text: Text) -> some View {
        Label {
            text.fixedSize(horizontal: false, vertical: true)
        } icon: {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange)
                .accessibilityHidden(true)
        }
        .font(.callout)
    }

    private var footer: some View {
        let enabled = model.enabledSegments
        let total = enabled.reduce(0) { $0 + $1.duration }
        return VStack(alignment: .leading, spacing: 10) {
            if model.isVideoIncomplete {
                notice(Text("Part of this video is missing from its file. The file may be damaged, or its download may have stopped early. Only segments that leave out the missing part can be exported."))
            }
            if !model.damagedRanges.isEmpty {
                notice(Text("Part of this video is damaged and may not play properly. It can be exported, but stays damaged."))
            }
            if model.hasUnreadableSound {
                notice(Text("macOS can't read some of this video's sound. It can't be played, and exports leave it out."))
            }
            VStack(alignment: .leading, spacing: 3) {
                if !model.mediaSummary.isEmpty {
                    Text(model.mediaSummary)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                        // All of it, as with many sound tracks.
                        .help(model.mediaSummary)
                }
                Group {
                    if model.isScanningKeyframes {
                        Text("Scanning keyframes…")
                    } else if model.areKeyframesUnavailable {
                        Text("Keyframes unavailable")
                    } else {
                        Text("\(model.keyframes.count) keyframes")
                    }
                }
                .font(.caption)
                    .foregroundStyle(.tertiary)
            }
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("\(enabled.count) of \(model.segments.count) segments")
                        .font(.callout)
                    // Not the length of the files: keyframe cuts can start earlier.
                    Text("Marked \(TimeFormat.string(total))",
                         comment: "Total length of the marked segments that will be exported, such as 00:01:05.250.")
                        .accessibilityLabel(Text("Marked \(TimeFormat.spoken(total))"))
                        .font(.system(.caption, design: .monospaced))
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button {
                    model.presentExportSheet()
                } label: {
                    Label("Export", systemImage: "square.and.arrow.up")
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .disabled(!model.canExport)
            }
        }
        .padding(14)
    }
}

private struct SegmentRow: View {
    @EnvironmentObject private var model: EditorModel
    let index: Int
    let segment: Segment

    private var isEnabled: Binding<Bool> {
        Binding(get: { segment.isEnabled },
                set: { model.setEnabled($0, for: segment.id) })
    }

    var body: some View {
        HStack(spacing: 10) {
            // VoiceOver reads the hidden label.
            Toggle("Include in export", isOn: isEnabled)
                .labelsHidden()
                .toggleStyle(.checkbox)
                .help("Include in export")
            HStack(spacing: 10) {
                ColorBar(segment: segment)
                VStack(alignment: .leading, spacing: 2) {
                    HStack {
                        Text(verbatim: "#\(index + 1)")
                            .font(.callout.weight(.semibold))
                        Spacer()
                        Text(TimeFormat.string(segment.duration))
                            .accessibilityLabel(TimeFormat.spoken(segment.duration))
                            .font(.system(.caption, design: .monospaced))
                            .foregroundStyle(.secondary)
                    }
                    Text(verbatim: "\(TimeFormat.string(segment.start)) → \(TimeFormat.string(segment.end))")
                        // The checkbox tells whether it's exported.
                        .accessibilityLabel(TimeFormat.spokenRange(from: segment.start, to: segment.end))
                        .font(.system(.caption, design: .monospaced))
                        .foregroundStyle(segment.isEnabled ? .primary : .tertiary)
                }
            }
            .padding(.vertical, 3)
            // Clicks go to the background.
            .allowsHitTesting(false)
        }
        .background {
            // The list reports only a changed selection. Behind the checkbox, which doesn't seek.
            Color.clear
                .contentShape(Rectangle())
                // Up to the next rows.
                .padding(.vertical, -4)
                .simultaneousGesture(TapGesture().onEnded {
                    // With Command, the click takes the selection away, but only afterwards.
                    guard segment.id == model.selectedSegmentID,
                          NSApp.currentEvent?.modifierFlags.contains(.command) != true else { return }
                    model.selectSegment(segment.id, seek: true)
                })
        }
    }
}

/// Reads the prominence itself: outside the row's stack, it's that of the whole list.
private struct ColorBar: View {
    @Environment(\.backgroundProminence) private var backgroundProminence
    let segment: Segment

    var body: some View {
        RoundedRectangle(cornerRadius: 3)
            .fill(segment.color.opacity(segment.isEnabled ? 1 : 0.3))
            .frame(width: 6, height: 34)
            .background {
                // Blue would be invisible on a selected row.
                if backgroundProminence == .increased {
                    RoundedRectangle(cornerRadius: 4.5).fill(.white).padding(-1.5)
                }
            }
    }
}
