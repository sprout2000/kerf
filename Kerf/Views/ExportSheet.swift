import AppKit
import SwiftUI

struct ExportSheet: View {
    @EnvironmentObject private var model: EditorModel
    @Environment(\.dismiss) private var dismiss

    @AppStorage("exportMode") private var mode: ExportMode = .separate
    @AppStorage("exportContainer") private var container: ContainerFormat = .source
    @AppStorage("exportCutMode") private var cutMode: CutMode = .keyframe

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("Export")
                .font(.title2.weight(.semibold))
                .padding([.horizontal, .top], 20)

            Form {
                Section {
                    Picker("Output", selection: $mode) {
                        Text("Separate file for each segment").tag(ExportMode.separate)
                        Text("Merge segments into one file").tag(ExportMode.merge)
                    }
                    .pickerStyle(.radioGroup)

                    Picker("Format", selection: $container) {
                        Text("Same as source (.\(sourceExtension))").tag(ContainerFormat.source)
                        Text("QuickTime (.mov)").tag(ContainerFormat.mov)
                        Text("MPEG-4 (.mp4)").tag(ContainerFormat.mp4)
                    }
                } footer: {
                    let notes = [timecodeNote, chapterNote, soundNote].compactMap { $0 }
                    // Even an empty footer would take up space.
                    if !notes.isEmpty { footnote(notes.joined(separator: "\n")) }
                }

                Section {
                    Picker("Cut", selection: $cutMode) {
                        Text("Keyframe cut").tag(CutMode.keyframe)
                        Text("Precise cut").tag(CutMode.precise)
                    }
                    .pickerStyle(.radioGroup)
                } footer: {
                    let playback = model.playbackOnMac(mode: mode, cutMode: cutMode)
                    VStack(alignment: .leading, spacing: 6) {
                        footnote(cutModeDescription(playsEverywhere: playback == .plays))
                        if let leadInNote { footnote(leadInNote) }
                        if model.startsSomeEarlier(mode: mode, cutMode: cutMode) {
                            footnote(String(localized: "Some segments will start a few frames earlier, because macOS can't export their first frames otherwise."))
                        }
                        if playback == .unknown {
                            footnote(String(localized: "Without the keyframes, it isn't known whether QuickTime Player can show the exported video properly."))
                        }
                        ForEach([keptPartsWarning, playback == .mayNotPlay ? playbackWarning : nil].compactMap { $0 }, id: \.self) { warning in
                            Label { footnote(warning) } icon: {
                                Image(systemName: "exclamationmark.triangle.fill")
                                    .font(.caption)
                                    .foregroundStyle(.orange)
                            }
                        }
                    }
                }

                Section {
                    LabeledContent("Save to") {
                        HStack {
                            Text(model.exportFolder?.shownPath ?? "")
                                .lineLimit(1)
                                .truncationMode(.middle)
                                .foregroundStyle(.secondary)
                            Button("Choose…", action: chooseFolder)
                        }
                    }
                }
            }
            .formStyle(.grouped)

            HStack {
                Text("Segments: \(model.enabledSegments.count) · Streams are copied without re-encoding")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                Button("Cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("Export") {
                    guard let folder = model.exportFolder else { return }
                    model.export(with: ExportOptions(mode: mode, container: container,
                                                     cutMode: cutMode, folder: folder))
                }
                .keyboardShortcut(.defaultAction)
                // The sheet stays clickable while it closes, such as because another video was loaded.
                .disabled(model.exportFolder == nil || !model.isExportSheetPresented)
            }
            .padding(20)
        }
        .frame(width: 520)
    }

    private func footnote(_ text: String) -> some View {
        Text(text)
            .font(.caption)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }

    /// Not always that of the source: other formats, such as 3GP, are saved as QuickTime files.
    private var sourceExtension: String {
        model.url.map { Exporter.fileType(for: .source, source: $0).1 } ?? ""
    }

    private var timecodeNote: String? {
        switch model.timecodeLoss(mode: mode, container: container, cutMode: cutMode) {
        case .gapsOrOverlaps:
            return String(localized: "This video's timecode will be left out, because the merged segments leave gaps or overlap.")
        case .format:
            return String(localized: "This video's timecode will be left out. Only QuickTime (.mov) files keep it.")
        case nil:
            return nil
        }
    }

    private var merge: EditorModel.Merge? {
        mode == .merge ? model.merge(model.enabledSegments, cutMode: cutMode) : nil
    }

    private var chapterNote: String? {
        guard model.losesChapters(container: container) else { return nil }
        return String(localized: "This video's chapters will be left out. QuickTime (.mov) files keep them.")
    }

    private var soundNote: String? {
        model.hasUnreadableSound ? String(localized: "Some of this video's sound will be left out, because macOS can't read it.") : nil
    }

    /// Keyframes can be many seconds apart.
    private var leadInNote: String? {
        guard cutMode == .keyframe else { return nil }
        let leadIn = model.longestLeadIn(mode: mode)
        guard leadIn > TimeFormat.shortestSpoken else { return nil }
        // `keptPartsWarning` is about the other segments of a merge.
        return mode == .merge
            ? String(localized: "Extra video before the first segment: \(TimeFormat.spoken(leadIn)). A precise cut hides it.")
            : String(localized: "Extra video before a marked start: up to \(TimeFormat.spoken(leadIn)). A precise cut hides it.")
    }

    private var keptPartsWarning: String? {
        guard let kept = merge?.keptBetweenSegments, kept > TimeFormat.shortestSpoken else { return nil }
        return String(localized: "A keyframe cut can't leave out everything between the segments: \(TimeFormat.spoken(kept)) in total will still play. A precise cut hides it.")
    }

    private var playbackWarning: String {
        String(localized: "QuickTime Player and other apps that rely on macOS may show hardly any picture from the exported video, because of how the original was encoded. Some other players can play it.")
    }

    private func cutModeDescription(playsEverywhere: Bool) -> String {
        switch cutMode {
        case .keyframe:
            var preciseCuts: [String] = []
            if model.isScanningKeyframes {
                preciseCuts.append(String(localized: "Keyframes are still being scanned. Until the scan finishes, segments will start exactly where marked, as in a precise cut."))
            } else if model.areKeyframesUnavailable {
                preciseCuts.append(String(localized: "The keyframes of this video couldn't be read, so segments will start exactly where marked, as in a precise cut."))
            } else if model.hasSegmentsWithoutKeyframe {
                preciseCuts.append(String(localized: "Segments with no keyframe before them will start exactly where marked, as in a precise cut."))
            }
            if merge?.startsSomeWhereMarked == true {
                preciseCuts.append(String(localized: "Some segments will start exactly where marked, as in a precise cut, so that no frames are repeated."))
            }
            // Not all players support precise cuts.
            let text = playsEverywhere && preciseCuts.isEmpty
                ? String(localized: "Each segment starts at the nearest keyframe before the cut start. Plays everywhere, but may begin slightly earlier than marked.")
                : String(localized: "Each segment starts at the nearest keyframe before the cut start, so it may begin slightly earlier than marked.")
            return ([text] + preciseCuts).joined(separator: " ")
        case .precise:
            return String(localized: "Each segment starts exactly where marked. Frames before the cut are kept in the file but hidden with an edit list, which some players and editors ignore.")
        }
    }

    private func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.prompt = String(localized: "Choose")
        panel.directoryURL = model.exportFolder
        // Another video waits until the panel is closed.
        model.isChoosingFile = true
        defer { model.isChoosingFile = false }
        // The options may still have been closed in the meantime.
        if panel.runModal() == .OK, let url = panel.url, model.isExportSheetPresented {
            model.chosenExportFolder = url
        }
    }
}
