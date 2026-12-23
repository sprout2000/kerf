import SwiftUI

struct SegmentListView: View {
    @EnvironmentObject private var model: EditorModel

    private var selection: Binding<Segment.ID?> {
        Binding(get: { model.selectedSegmentID },
                set: { model.selectSegment($0, seek: true) })
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("Segments")
                    .font(.headline)
                Spacer()
                Button { model.addSegment() } label: { Image(systemName: "plus") }
                    .help("New segment at playhead (N)")
                Button { model.splitSelectedSegment() } label: { Image(systemName: "scissors") }
                    .help("Split segment at playhead (S)")
                    .disabled(model.selectedSegment == nil)
                Button { model.deleteSelectedSegment() } label: { Image(systemName: "minus") }
                    .help("Delete segment (⌫)")
                    .disabled(model.selectedSegment == nil)
            }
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
                List(selection: selection) {
                    ForEach(Array(model.segments.enumerated()), id: \.element.id) { index, segment in
                        SegmentRow(index: index, segment: segment)
                            .tag(segment.id)
                            .contextMenu {
                                Button("Go to Start") { model.selectSegment(segment.id, seek: true) }
                                Button("Go to End") {
                                    model.selectSegment(segment.id, seek: false)
                                    model.jumpToSelectedEdge(start: false)
                                }
                                Divider()
                                Button {
                                    toggle(segment.id)
                                } label: {
                                    if segment.isEnabled {
                                        Text("Exclude from Export")
                                    } else {
                                        Text("Include in Export")
                                    }
                                }
                                Button("Delete", role: .destructive) {
                                    model.selectSegment(segment.id, seek: false)
                                    model.deleteSelectedSegment()
                                }
                            }
                    }
                }
                .listStyle(.inset)
            }

            Divider()
            footer
        }
    }

    private func toggle(_ id: Segment.ID) {
        if let i = model.segments.firstIndex(where: { $0.id == id }) {
            model.segments[i].isEnabled.toggle()
        }
    }

    private var footer: some View {
        let enabled = model.enabledSegments
        let total = enabled.reduce(0) { $0 + $1.duration }
        return VStack(alignment: .leading, spacing: 10) {
            VStack(alignment: .leading, spacing: 3) {
                if !model.mediaSummary.isEmpty {
                    Text(model.mediaSummary)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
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
                    Text("Output \(TimeFormat.string(total))")
                        .font(.system(.caption, design: .monospaced))
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button {
                    model.isExportSheetPresented = true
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
                set: { newValue in
                    if let i = model.segments.firstIndex(where: { $0.id == segment.id }) {
                        model.segments[i].isEnabled = newValue
                    }
                })
    }

    var body: some View {
        HStack(spacing: 10) {
            Toggle("", isOn: isEnabled)
                .labelsHidden()
                .toggleStyle(.checkbox)
                .help("Include in export")
            RoundedRectangle(cornerRadius: 3)
                .fill(segment.color.opacity(segment.isEnabled ? 1 : 0.3))
                .frame(width: 6, height: 34)
            VStack(alignment: .leading, spacing: 2) {
                HStack {
                    Text(verbatim: "#\(index + 1)")
                        .font(.callout.weight(.semibold))
                    Spacer()
                    Text(TimeFormat.string(segment.duration))
                        .font(.system(.caption, design: .monospaced))
                        .foregroundStyle(.secondary)
                }
                Text(verbatim: "\(TimeFormat.string(segment.start)) → \(TimeFormat.string(segment.end))")
                    .font(.system(.caption, design: .monospaced))
                    .foregroundStyle(segment.isEnabled ? .primary : .tertiary)
            }
        }
        .padding(.vertical, 3)
    }
}
