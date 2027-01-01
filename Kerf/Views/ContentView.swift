import SwiftUI

struct ContentView: View {
    @EnvironmentObject private var model: EditorModel
    @State private var isDropTargeted = false

    var body: some View {
        Group {
            if model.url == nil {
                WelcomeView()
            } else {
                EditorView()
                    // The progress view only keeps the pointer out, not the keyboard or VoiceOver.
                    // The export's options don't end a drag that began before.
                    .disabled(!model.canOpen)
            }
        }
        .frame(minWidth: EditorView.minimumWidth, minHeight: 600)
        .navigationTitle(model.url?.shownName ?? "Kerf")
        .dropDestination(for: URL.self) { urls, _ in
            model.open(urls)
        } isTargeted: { isDropTargeted = $0 }
        .overlay {
            if isDropTargeted, model.canOpen {
                RoundedRectangle(cornerRadius: 12)
                    .strokeBorder(Color.accentColor, style: StrokeStyle(lineWidth: 3, dash: [10, 6]))
                    .padding(8)
                    .allowsHitTesting(false)
            }
        }
        .overlay(alignment: .top) {
            if let url = model.loadingURL {
                LoadingView(url: url, attempt: model.loadGeneration)
            }
        }
        .overlay {
            if model.isExporting {
                ExportProgressView()
            }
        }
        .sheet(isPresented: $model.isExportSheetPresented) {
            ExportSheet()
        }
        .alert("Something went wrong",
               isPresented: Binding(get: { model.errorMessage != nil },
                                    set: { if !$0 { model.dismissError() } })) {
            // Captured, as dismissing the alert goes on to the next error.
            let saved = model.exportedDespiteError
            if !saved.isEmpty {
                Button("Show in Finder") { model.reveal(saved) }
            }
            Button("OK", role: .cancel) {}
        } message: {
            Text(model.errorMessage ?? "")
        }
        .alert(exportAlertTitle,
               isPresented: Binding(get: { model.exportResult != nil },
                                    set: { if !$0 { model.exportResult = nil } }),
               presenting: model.exportResult) { result in
            Button("Show in Finder") { model.reveal(result.files) }
            Button("OK", role: .cancel) {}
        } message: { result in
            Text(model.withExportNotes(result.message))
        }
    }

    private var exportAlertTitle: LocalizedStringKey {
        if case .cancelled = model.exportResult { return "Export cancelled" }
        return "Export finished"
    }
}

struct WelcomeView: View {
    @EnvironmentObject private var model: EditorModel

    var body: some View {
        VStack(spacing: 18) {
            Image(systemName: "scissors")
                .font(.system(size: 56, weight: .light))
                .foregroundStyle(.secondary)
            Text("Drop a video here")
                .font(.title2.weight(.semibold))
            Text("Cut and trim videos without re-encoding.\nMOV, MP4, M4V and TS files that macOS can play are supported.")
                .multilineTextAlignment(.center)
                .foregroundStyle(.secondary)
            Button("Open Video…") { model.presentOpenPanel() }
                .controlSize(.large)
                .keyboardShortcut(.defaultAction)
        }
        .padding(40)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(.background)
    }
}

struct EditorView: View {
    @EnvironmentObject private var model: EditorModel

    /// Fits the control bar without its button titles.
    static let minimumWidth: CGFloat = 960
    static let sidebarWidth: CGFloat = 300
    static let controlBarPadding: CGFloat = 12

    var body: some View {
        HStack(spacing: 0) {
            VStack(spacing: 0) {
                PlayerView()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    // Not under the title bar, which would look gray there.
                    .background(.black, ignoresSafeAreaEdges: [])
                Divider()
                CutTimeline(playhead: model.playhead)
                    .padding(.horizontal, 8)
                    .padding(.top, 8)
                ControlBar()
                    .padding(.horizontal, Self.controlBarPadding)
                    .padding(.vertical, 10)
            }
            Divider()
            SegmentListView()
                .frame(width: Self.sidebarWidth)
        }
    }
}

/// Only appears if opening the file takes a while, as it would flicker otherwise.
struct LoadingView: View {
    let url: URL
    /// Another number each time a file is opened, even if it's the same one again.
    let attempt: Int
    /// How long opening takes until the view says why that may be. Tests shorten it.
    var patience = Duration.seconds(5)
    @State private var isShown = false
    @State private var isSlow = false

    var body: some View {
        ZStack {
            if isShown {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    ProgressView()
                        .controlSize(.small)
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Opening “\(url.shownName)”…")
                            .lineLimit(1)
                            .truncationMode(.middle)
                        if isSlow {
                            Text("This is taking a while. The file may be large, or its disk may not be responding. You can open another video in the meantime.")
                                .font(.callout)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16))
                .frame(maxWidth: 480)
                .padding(.top, 12)
            }
        }
        .allowsHitTesting(false)
        // Starts again each time: the disk may respond now, or be another one.
        .task(id: attempt) {
            isShown = false
            isSlow = false
            do {
                try await Task.sleep(for: .milliseconds(400))
                isShown = true
                // The time that the Mac sleeps doesn't count.
                try await Task.sleep(for: patience, clock: .suspending)
                isSlow = true
            } catch {}
        }
    }
}

struct ExportProgressView: View {
    @EnvironmentObject private var model: EditorModel

    var body: some View {
        ZStack {
            Color.black.opacity(0.35).ignoresSafeArea()
            VStack(spacing: 14) {
                Text(model.isCancellingExport ? String(localized: "Cancelling…") : model.exportStatus)
                    .font(.headline)
                ExportProgressBar(progress: model.exportProgress)
                    .frame(width: 280)
                Button("Cancel") { model.cancelExport() }
                    .keyboardShortcut(.cancelAction)
                    .disabled(model.isCancellingExport)
            }
            .padding(24)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14))
        }
    }
}

private struct ExportProgressBar: View {
    @ObservedObject var progress: ExportProgress

    var body: some View { ProgressView(value: progress.fraction) }
}
