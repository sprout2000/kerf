@preconcurrency import AVFoundation
import AppKit
import Combine
import UniformTypeIdentifiers

enum EditorError: LocalizedError {
    case unsupported(String)
    /// The file is empty, or only has zeros.
    case noContent(String)
    /// The same, but only parts of a large file were read.
    case probablyNoContent(String)

    var errorDescription: String? {
        switch self {
        case .unsupported(let name):
            return String(localized: "“\(name)” can't be opened. Kerf supports video files that macOS can play (MOV, MP4, M4V, TS).")
        case .noContent(let name):
            return String(localized: "“\(name)” can't be opened because it has no content. Recording or copying it may have failed.")
        case .probablyNoContent(let name):
            return String(localized: "“\(name)” can't be opened because it seems to have no content. Recording or copying it may have failed, or its download may be incomplete.")
        }
    }
}

/// How an export ended, with the files it saved.
enum ExportResult {
    case finished([URL])
    /// A later frame may appear too early in the merged file, at a time in seconds.
    case finishedWithEarlyFrame(URL, at: Double)
    /// Cancelled after saving some of the segments.
    case cancelled([URL], segmentCount: Int)

    var files: [URL] {
        switch self {
        case .finished(let files), .cancelled(let files, _): files
        case .finishedWithEarlyFrame(let file, _): [file]
        }
    }

    var message: String {
        switch self {
        case .cancelled(let files, let segmentCount):
            return String(localized: "Segments exported before you cancelled: \(files.count) of \(segmentCount)")
        case .finishedWithEarlyFrame(let file, let seconds):
            let (name, time) = (file.shownName, TimeFormat.string(seconds))
            return String(localized: "“\(name)” was saved, but a later picture may appear too early around \(time). If it does, export it again with “Separate file for each segment”.",
                          comment: "After merging segments: a file name and a time such as 00:01:02.345.")
        case .finished(let files) where files.count == 1:
            return files[0].shownName
        case .finished(let files):
            return String(localized: "\(files.count) files were created.")
        }
    }
}

/// How many items a message lists at most. An alert can't be scrolled.
private let mostListed = 10

/// The first of too many items to list in a message. Nil if there aren't too many.
private func firstOnes(of items: [String]) -> String? {
    items.count > mostListed ? items.prefix(mostListed).joined(separator: ", ") + ", …" : nil
}

/// Why segments couldn't be exported.
struct ExportFailures {
    private var reasons: [(text: String, segments: [Int])] = []

    var isEmpty: Bool { reasons.isEmpty }

    /// `segment` is its number in the list, or nil for the reason that ended the export.
    mutating func add(_ reason: String, segment: Int?) {
        if let segment, let i = reasons.firstIndex(where: { $0.text == reason }) {
            reasons[i].segments.append(segment)
        } else {
            reasons.append((reason, segment.map { [$0] } ?? []))
        }
    }

    /// Each reason once, with its segments unless it kept all of them from being exported.
    func message(exported: Int, of count: Int, isCancelled: Bool = false) -> String {
        if exported == 0, reasons.count == 1, !isCancelled { return reasons[0].text }
        var parts = reasons.map { reason in
            guard !reason.segments.isEmpty else { return reason.text }
            let numbers = reason.segments.map { "#\($0)" }
            let list = firstOnes(of: numbers) ?? numbers.joined(separator: ", ")
            return String(localized: "Segments not exported: \(list)") + "\n" + reason.text
        }
        parts.append(isCancelled
            ? String(localized: "Segments exported before you cancelled: \(exported) of \(count)")
            : String(localized: "Segments exported: \(exported) of \(count)"))
        return parts.joined(separator: "\n\n")
    }
}

/// The time shown. It changes 30 times a second during playback, so only the views that show it
/// observe it.
@MainActor
final class Playhead: ObservableObject {
    @Published fileprivate(set) var time: Double = 0

    /// Whole seconds during playback, so VoiceOver doesn't talk over the video all the time.
    func accessibilityTime(isPlaying: Bool) -> Double {
        isPlaying ? time.rounded(.down) : time
    }
}

/// How loud the video plays, from 0 to 1. Exports keep their sound as it is. Remembered for the next launch.
/// It has observers of its own, as it changes all the time while the slider is dragged.
@MainActor
final class PlaybackVolume: ObservableObject {
    static let key = "playbackVolume"
    @Published var level: Double {
        didSet {
            player.volume = Float(level)
            defaults.set(level, forKey: Self.key)
        }
    }
    private let player: AVPlayer
    private let defaults: UserDefaults

    init(player: AVPlayer, defaults: UserDefaults) {
        self.player = player
        self.defaults = defaults
        level = min(max(defaults.object(forKey: Self.key) as? Double ?? 1, 0), 1)
        player.volume = Float(level)
    }
}

/// How much of an export is done, from 0 to 1. It changes about 10 times a second, so only the bar observes it.
@MainActor
final class ExportProgress: ObservableObject {
    @Published fileprivate(set) var fraction: Double = 0
}

@MainActor
final class EditorModel: ObservableObject {
    // MARK: Media
    let player = AVPlayer()
    let playbackVolume: PlaybackVolume
    /// Nil once the disk with the video is disconnected. See `releaseVideo`.
    private(set) var asset: AVURLAsset?
    /// For merged exports; see `Exporter.secondCopy`.
    private var assetCopy: AVURLAsset?
    @Published private(set) var url: URL? {
        didSet {
            isURLDisconnected = false
            // Another disk may have the place of the chosen folder by now.
            if chosenExportFolder == nil { rememberExportDisk() }
        }
    }
    /// Another disk may take the place of the one that `url` is on then. That can be a link to another disk.
    private var isURLDisconnected = false
    @Published private(set) var duration: Double = 0
    @Published private(set) var frameRate: Double = 30
    @Published private(set) var mediaSummary: String = ""
    /// Exports leave it out; see `UnreadableSound`.
    @Published private(set) var hasUnreadableSound = false
    private var isH264 = false
    private var hasTimecode = false
    private var hasChapters = false
    /// Exact keyframe times, in order. `keyframes` has the same times in seconds.
    @Published private(set) var keyframeTimes: [CMTime] = [] {
        didSet { keyframes = keyframeTimes.map(\.seconds) }
    }
    private(set) var keyframes: [Double] = []
    private enum KeyframeScan: Equatable {
        case scanning, failed, finished
        case incompleteVideo(missing: [ClosedRange<Double>])
    }
    @Published private var keyframeScan = KeyframeScan.finished
    var isScanningKeyframes: Bool { keyframeScan == .scanning }
    /// The scan failed. Keyframe cuts then start exactly where marked.
    var areKeyframesUnavailable: Bool { keyframeScan == .failed }
    private var areKeyframesKnown: Bool { !isScanningKeyframes && !areKeyframesUnavailable }
    /// The scan found that frames or sound are missing from the file.
    var isVideoIncomplete: Bool {
        if case .incompleteVideo = keyframeScan { true } else { false }
    }
    /// The parts of an incomplete video that can't be exported, in order.
    var missingRanges: [ClosedRange<Double>] {
        if case .incompleteVideo(let missing) = keyframeScan { missing } else { [] }
    }
    /// The parts with damaged frames, in order. They can be exported, but stay damaged.
    @Published private(set) var damagedRanges: [ClosedRange<Double>] = []
    /// In order; see `KeyframeScanner.Result`.
    private var openKeyframes: [CMTime] = []
    /// The rest of `keyframeTimes`.
    private var closedKeyframes: [CMTime] = []
    private var assetDuration = CMTime.zero
    /// A multiple of the video track's timescale, so frame times convert without rounding.
    private var timescale: CMTimeScale = 90_000
    private var frameStepper: FrameStepper? {
        didSet { exportableStarts = [:] }
    }
    /// Those found by `frameStepper` so far. The export options need them each time they're drawn. Forgotten when
    /// these open and when the export starts, as the disk may not have responded before.
    private var exportableStarts: [CMTime: CMTime] = [:]

    // MARK: Playback
    let playhead = Playhead()
    /// The model doesn't announce its changes: views observe `playhead`.
    var currentTime: Double { playhead.time }
    @Published private(set) var isPlaying = false
    /// The running seek, until it finishes. The player still reports older times meanwhile.
    /// `time` is where to end up; newer seeks move it on meanwhile.
    private var pendingSeek: (id: UUID, time: CMTime)?
    private var itemObservation: NSKeyValueObservation?
    private var failureObservation: AnyCancellable?
    private var volumeObservations: Set<AnyCancellable> = []
    /// Where the disk with the video is mounted.
    private var volume: URL?
    /// Tells whether a file was changed.
    private struct FileVersion: Equatable {
        let size: Int
        let modificationDate: Date
    }
    private var fileVersion: FileVersion?
    /// Where a file is on its disk, wherever that is mounted.
    private struct PlaceOnDisk: Equatable {
        let disk: String
        let path: String
    }
    private var placeOnDisk: PlaceOnDisk?
    /// Where the disk with the video was mounted until it was disconnected.
    private var lostVolume: URL?
    /// All since the launch, for a video that is still being opened. See `volumeChanged`.
    private var changedVolumes: [String] = []
    /// Since the last export began, as its files are offered in the Finder afterwards.
    private var renamedVolumes: [(old: URL, new: URL)] = []

    // MARK: Segments
    @Published var segments: [Segment] = []
    @Published var selectedSegmentID: Segment.ID? { didSet { revealCount += 1 } }
    /// Changes whenever the list should scroll to the selected segment: when one is selected, even if it
    /// already was, or its row moves. Not published: `selectedSegmentID` or `segments` is each time.
    private(set) var revealCount = 0
    private var nextColorIndex = 0
    /// The first segment as it was when the video was opened, and all that were exported since without a
    /// frame that may appear too early.
    private var settledSegments: [Segment] = []
    /// Edits can't be undone, so opening another video or quitting would lose these for good.
    var hasSegmentsToLose: Bool {
        !segments.allSatisfy { segment in
            settledSegments.contains { $0.id == segment.id && $0.start == segment.start && $0.end == segment.end }
        }
    }

    /// Called when an action can't be performed. Tests replace it to stay silent.
    var beep: () -> Void = { NSSound.beep() }
    /// Asks whether to open the video at the URL and lose the segments of this one. Tests replace it.
    lazy var confirmDiscardingSegments: (URL) async -> Bool = { [unowned self] in await askToDiscardSegments(for: $0) }
    /// Tests replace it to make the scan fail.
    var scanForKeyframes: (AVAsset, AVAssetTrack) async throws -> KeyframeScanner.Result = KeyframeScanner.scan
    /// Tests replace it to act like a disk that doesn't respond.
    var findOriginal: @Sendable (URL) throws -> URL = EditorModel.original
    /// Tests replace it to act like a disk that stops responding.
    var checkContent: @Sendable (URL, _ isCancelled: () -> Bool) throws -> Content = EditorModel.content
    /// How long looking for the reason of an error may hold it up.
    var checkLimit = Duration.seconds(2)
    /// Tests replace it to act like a disk that responds late or is renamed meanwhile.
    var findDisk: @Sendable (URL) -> String? = { $0.diskUUID }
    /// Tests replace it to act like a folder that doesn't respond.
    var findUniqueURL: @Sendable (_ folder: URL, _ baseName: String, _ suffix: String, _ ext: String) -> URL
        = Exporter.uniqueURL(in:baseName:suffix:ext:)
    /// Tests replace these for the same reason.
    var makeWorkFolder: @Sendable (URL) throws -> URL = { try WorkFolders().make(for: $0) }
    var writeSnapshot: @Sendable (Data, URL) throws -> Void = { try $0.write(to: $1, options: .atomic) }
    /// Why the Mac doesn't go to sleep during an export, as `pmset -g assertions` shows it. Tests replace it to
    /// tell their exports apart.
    var exportActivityReason = "Exporting video"
    /// Tests replace it to get a merged file with a frame that appears too early.
    var cutPlacements = Exporter.CutPlacement.all

    // MARK: UI state
    @Published var isExportSheetPresented = false
    /// Kept until another video is loaded. Without one, exports go next to the video.
    @Published var chosenExportFolder: URL? {
        didSet {
            isExportFolderDisconnected = false
            rememberExportDisk()
        }
    }
    /// Another disk may take the place of the one with the chosen folder then.
    private var isExportFolderDisconnected = false
    /// The UUID of that disk, if the video was on it, too.
    private var lostExportDisk: String?
    var exportFolder: URL? { chosenExportFolder ?? url?.deletingLastPathComponent() }
    /// Finds the UUID of the disk with `exportFolder`, as another one may take its place. Nil for disks
    /// without one, such as network drives: the address of the same drive can change.
    private(set) var exportDisk: Task<String?, Never>?
    private struct ErrorReport: Equatable {
        let message: String
        /// Files saved although an export failed, offered along with the message.
        let savedFiles: [URL]
    }
    /// The first one is on screen until it's dismissed. An open alert wouldn't show any changes.
    @Published private var errors: [ErrorReport] = []
    var errorMessage: String? { errors.first?.message }
    var exportedDespiteError: [URL] { errors.first?.savedFiles ?? [] }
    /// The file being opened. The previous video can still be used meanwhile.
    @Published private(set) var loadingURL: URL?
    @Published private(set) var isExporting = false
    /// The export was cancelled, but still has to clean up.
    @Published private(set) var isCancellingExport = false
    @Published private var isConfirmingDiscard = false
    /// While the question whether to quit is open. No other video is opened behind it.
    @Published var isAskingToQuit = false
    /// While a panel for choosing a video or a folder is shown.
    var isChoosingFile = false
    /// Nothing new can be started then, as quitting wouldn't wait for it.
    @Published private(set) var isQuitting = false
    let exportProgress = ExportProgress()
    @Published private(set) var exportStatus: String = ""
    @Published var exportResult: ExportResult?
    /// Shown along with `exportResult`, if the sound of the saved files may be wrong.
    private(set) var exportSoundNote: String?
    /// Says where the last export lost pictures of a damaged video, if it did.
    private(set) var exportPictureNote: String?

    private var timeObserver: Any?
    private var statusObservation: NSKeyValueObservation?
    private var keyframeTask: Task<Void, Never>?
    /// How long a cancelled export may take to clean up: its volume may not respond.
    var cancelLimit = Duration.seconds(5)
    /// In seconds. Only damaged files claim to be longer than these 30 years. At any timescale,
    /// times up to here fit into the integers of `CMTime`.
    static let longestDuration = 1e9
    /// Bumped by each `load` and export, so a slower, older load can't replace the video.
    private(set) var loadGeneration = 0
    /// Another number each time editing starts anew, but not when a disconnected video is back.
    private(set) var editingSession = 0
    private var exportTask: Task<Void, Never>?
    /// The latest snapshot saved in each file, kept until all are done.
    private var snapshotTasks: [URL: Task<Void, Never>] = [:]
    private var unsavedSnapshots = 0
    var isSavingSnapshots: Bool { unsavedSnapshots > 0 }

    init(defaults: UserDefaults = .standard) {
        playbackVolume = PlaybackVolume(player: player, defaults: defaults)
        player.actionAtItemEnd = .pause
        // Not the default on macOS.
        player.preventsDisplaySleepDuringVideoPlayback = true
        timeObserver = player.addPeriodicTimeObserver(forInterval: CMTime(value: 1, timescale: 30), queue: .main) { [weak self] time in
            MainActor.assumeIsolated {
                guard let self, self.pendingSeek == nil else { return }
                let seconds = time.seconds
                // The player may report a time slightly after the end.
                if seconds.isFinite { self.playhead.time = self.clamped(seconds) }
            }
        }
        statusObservation = player.observe(\.timeControlStatus, options: [.initial, .new]) { [weak self] player, _ in
            let playing = player.timeControlStatus != .paused
            Task { @MainActor in self?.isPlaying = playing }
        }
        let center = NSWorkspace.shared.notificationCenter
        center.publisher(for: NSWorkspace.didUnmountNotification)
            .compactMap { $0.userInfo?[NSWorkspace.volumeURLUserInfoKey] as? URL }
            .sink { [weak self] volume in MainActor.assumeIsolated { self?.volumeChanged(from: volume, to: nil) } }
            .store(in: &volumeObservations)
        center.publisher(for: NSWorkspace.didRenameVolumeNotification)
            .sink { [weak self] notification in
                guard let old = notification.userInfo?[NSWorkspace.oldVolumeURLUserInfoKey] as? URL,
                      let new = notification.userInfo?[NSWorkspace.volumeURLUserInfoKey] as? URL else { return }
                MainActor.assumeIsolated { self?.volumeChanged(from: old, to: new) }
            }
            .store(in: &volumeObservations)
    }

    // MARK: - Derived

    var hasVideo: Bool { url != nil }
    var enabledSegments: [Segment] {
        segments.filter { $0.isEnabled && $0.duration > 0 }.sorted { $0.start < $1.start }
    }
    /// Opening, playback and edits wait while an export's options or progress cover the window:
    /// what is exported must not change unseen. The same goes for the question whether to discard
    /// the segments. Nor can anything be started while quitting.
    var canOpen: Bool { !isBusy && !isExportSheetPresented }
    private var isBusy: Bool { isExporting || isConfirmingDiscard || isAskingToQuit || isQuitting }
    /// Not behind a message either: it may name segments by their numbers. All edits check this themselves, as
    /// a button that was pressed before the message opened still acts when it's released.
    var canEdit: Bool { hasVideo && canOpen && errorMessage == nil && exportResult == nil }
    var canExport: Bool { canEdit && !enabledSegments.isEmpty }
    var canSaveSnapshot: Bool { hasVideo && !isQuitting }
    private func index(of id: Segment.ID?) -> Int? { segments.firstIndex { $0.id == id } }
    var selectedIndex: Int? { index(of: selectedSegmentID) }
    var selectedSegment: Segment? { selectedIndex.map { segments[$0] } }
    func segment(_ id: Segment.ID) -> Segment? { segments.first { $0.id == id } }
    /// The earliest end of a segment that starts at `start`: segments last at least one frame.
    /// A frame may stay on screen for seconds, as in screen recordings, so an average frame
    /// is enough too. The rest of a frame isn't, if `start` is in the middle of one.
    private func earliestEnd(from start: Double) -> Double {
        guard let frameStepper else { return start + 1 / frameRate }
        return start + min(frameStepper.frameDuration(at: mediaTime(start)).seconds, 1 / frameRate)
    }
    private func latestStart(to end: Double) -> Double {
        guard let frameStepper else { return end - 1 / frameRate }
        return max(frameStepper.time(from: mediaTime(end), by: -1).seconds, end - 1 / frameRate)
    }
    private func isLongEnough(from start: Double, to end: Double) -> Bool {
        start < end && end >= earliestEnd(from: start) - 1 / Double(timescale)
    }
    /// Where the player is or, during a seek, where it will be.
    var playerTime: CMTime { pendingSeek?.time ?? player.currentTime() }
    /// `playerTime`, or where the video has no frame, the time of the one the player still shows.
    var snapshotTime: CMTime { frameStepper?.timeWithFrame(near: playerTime) ?? playerTime }
    /// The time for cut points and steps. During playback `currentTime` lags behind by up to 1/30 s.
    private var exactTime: Double {
        guard player.timeControlStatus != .paused, pendingSeek == nil else { return currentTime }
        let seconds = player.currentTime().seconds
        return seconds.isFinite ? clamped(seconds) : currentTime
    }
    /// `time`, kept within the video.
    func clamped(_ time: Double) -> Double { min(max(0, time), duration) }

    // MARK: - Opening

    /// Of videos that macOS can play, although it doesn't know these names.
    private static let camcorderExtensions = ["m2t", "mod"]

    func presentOpenPanel() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.movie] + Self.camcorderExtensions.compactMap { UTType(filenameExtension: $0) }
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        isChoosingFile = true
        defer { isChoosingFile = false }
        if panel.runModal() == .OK, let url = panel.url {
            open(url)
        }
    }

    /// Opens the first video that can be played, or else the first other video or file that may be one, and says so if there are more. Without any, an error names the first file.
    @discardableResult
    func open(_ urls: [URL]) -> Bool {
        // By name only, as reading the files could take long.
        func contentType(_ url: URL) -> UTType? { UTType(filenameExtension: url.pathExtension) }
        func isMovie(_ url: URL) -> Bool { contentType(url)?.conforms(to: .movie) == true }
        // Some movies can't be played, such as WebM. The list has audio types too.
        let playableTypes = AVURLAsset.audiovisualTypes().compactMap { UTType($0.rawValue) }.filter { $0.conforms(to: .movie) }
        func isCamcorderVideo(_ url: URL) -> Bool { Self.camcorderExtensions.contains(url.pathExtension.lowercased()) }
        func isVideo(_ url: URL) -> Bool {
            // Other files end in `.mod` too, such as music.
            contentType(url).map(playableTypes.contains) ?? false || isCamcorderVideo(url) && url.pathExtension.lowercased() != "mod"
        }
        // Aliases have no usable extension: what the Finder adds to the name follows it, in some languages
        // without a space, as in “movのエイリアス”. The system doesn't know MKV, just like subtitles.
        func mayBeVideo(_ url: URL) -> Bool {
            let ext = url.pathExtension
            return isMovie(url) || isCamcorderVideo(url) || contentType(url) == nil || ext.lowercased() == "mkv" || !ext.allSatisfy(\.isASCII)
        }
        let files = urls.filter { $0.isFileURL && !$0.hasDirectoryPath }
        // A movie that can't be played is still what the error should name, rather than a file without an extension.
        guard let url = files.first(where: isVideo) ?? files.first(where: isCamcorderVideo) ?? files.first(where: isMovie) ?? files.first(where: mayBeVideo)
                ?? files.first ?? urls.first else { return false }
        return open(url, ignoringOthers: files.filter(mayBeVideo).count > 1)
    }

    /// Refused while `canOpen` is false, and for web links.
    @discardableResult
    func open(_ url: URL, ignoringOthers: Bool = false) -> Bool {
        // A link dragged from a browser is a URL too.
        guard canOpen, url.isFileURL else { beep(); return false }
        // One that is still loading must not ask about the segments anymore.
        loadGeneration += 1
        restoreWindows()
        Task {
            // Otherwise an error or a newer video is shown instead.
            if await load(url), ignoringOthers {
                reportError(String(localized: "Only one video can be open at a time. The others were ignored."))
            }
        }
        return true
    }

    /// A minimized window would hide the opened video or the export sheet.
    private func restoreWindows() {
        NSApp.windows.filter(\.isMiniaturized).forEach { $0.deminiaturize(nil) }
    }

    private func askToDiscardSegments(for newURL: URL) async -> Bool {
        restoreWindows()
        // Not `canBecomeMain`: it's false while the app is hidden or the window leaves the Dock.
        guard let window = NSApp.windows.first(where: \.isEditorWindow)
        else { return false }
        let alert = discardAlert(title: String(localized: "Discard your segments and open “\(newURL.shownName)”?"),
                                 button: String(localized: "Discard and Open"))
        // Unlike `runModal`, this doesn't block the main actor. It waits for a sheet that is still open.
        return await alert.beginSheetModal(for: window) == .alertFirstButtonReturn
    }

    var segmentsLostNote: String {
        String(localized: "Your segments in “\(url?.shownName ?? "")” will be lost.")
    }

    /// Its first button discards the segments of the open video, the second one cancels.
    func discardAlert(title: String, button: String) -> NSAlert {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = segmentsLostNote
        let discard = alert.addButton(withTitle: button)
        discard.hasDestructiveAction = true
        // Not with Return, which would be too easy.
        discard.keyEquivalent = ""
        alert.addButton(withTitle: String(localized: "Cancel"))
        return alert
    }

    /// The file that a Finder alias stands for. Other files, and symbolic links, stay as they are.
    @Sendable private nonisolated static func original(of url: URL) throws -> URL {
        let values = try? url.resourceValues(forKeys: [.isAliasFileKey, .isSymbolicLinkKey])
        guard values?.isAliasFile == true, values?.isSymbolicLink != true,
              // An alias that was overwritten with a video is still marked as one.
              (try? URL.bookmarkData(withContentsOf: url)) != nil else { return url }
        return try URL(resolvingAliasFileAt: url)
    }

    /// `none` means that the file is empty or only has zeros, as after a failed recording or copy.
    enum Content { case some, none, probablyNone }

    /// Of a large file, only reads parts from all over it.
    @Sendable private nonisolated static func content(of url: URL, isCancelled: () -> Bool) throws -> Content {
        let partSize = 65_536, partCount = 64
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        let lastStart = max(0, Int(try file.seekToEnd()) - partSize)
        // Small files are read as a whole.
        let step = max(partSize, lastStart / (partCount - 1))
        for start in Array(stride(from: 0, to: lastStart, by: step)) + [lastStart] {
            if isCancelled() { throw CancellationError() }
            try file.seek(toOffset: UInt64(start))
            if let part = try file.read(upToCount: partSize), part.contains(where: { $0 != 0 }) { return .some }
        }
        return step == partSize ? .none : .probablyNone
    }

    /// `some` as well if the file can't be read, or not in time: its disk may have stopped responding.
    private func knownContent(of url: URL) async -> Content {
        let check = Task { [checkContent] in
            try await BlockingIO.run { isCancelled in try checkContent(url, isCancelled) }
        }
        let timeout = Task { [checkLimit] in
            try await Task.sleep(for: checkLimit)
            check.cancel()
        }
        defer { timeout.cancel() }
        return (try? await check.value) ?? .some
    }

    /// Returns whether the video is open now.
    @discardableResult
    func load(_ url: URL) async -> Bool {
        loadGeneration += 1
        let generation = loadGeneration
        loadingURL = url
        var foundURL: URL?
        do {
            let url = try await BlockingIO.run { [findOriginal] _ in try findOriginal(url) }
            foundURL = url
            let earlierChanges = changedVolumes.count
            let (volume, fileVersion, placeOnDisk) = try await BlockingIO.run { _ in
                let file = url.resolvingSymlinksInPath()
                let values = try? file.resourceValues(forKeys: [
                    .volumeURLKey, .fileSizeKey, .contentModificationDateKey, .volumeUUIDStringKey,
                ])
                var version: FileVersion?
                if let size = values?.fileSize, let date = values?.contentModificationDate {
                    version = FileVersion(size: size, modificationDate: date)
                }
                var place: PlaceOnDisk?
                if let disk = values?.volumeUUIDString, let path = file.pathOnVolume {
                    place = PlaceOnDisk(disk: disk, path: path)
                }
                return (values?.volume, version, place)
            }
            let asset = AVURLAsset(url: url, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
            let assetCopy = Exporter.secondCopy(of: asset)
            // Not waited for: if it fails, only exports that need it do.
            Task { _ = try? await assetCopy?.load(.tracks) }
            let (isPlayable, cmDuration, tracks) = try await asset.load(.isPlayable, .duration, .tracks)
            let seconds = cmDuration.seconds
            guard isPlayable, seconds > 0, seconds <= Self.longestDuration else {
                throw EditorError.unsupported(url.shownName)
            }

            // Audio files are playable too, but have nothing to cut here.
            guard let videoTrack = try await Self.displayedVideoTrack(of: asset) else {
                throw EditorError.unsupported(url.shownName)
            }
            await TransportStream.rememberContents(of: asset)
            let frameSource = try await FrameStepper.Source(videoTrack, duration: cmDuration)
            let frameStepper = frameSource.frames()
            let isH264 = try await videoTrack.load(.formatDescriptions).contains { $0.mediaSubType == .h264 }
            let summary = await MediaSummary.describe(asset)
            let trackIDs = Set(tracks.map(\.trackID))
            let hasUnreadableSound = try await BlockingIO.run { isCancelled in
                UnreadableSound.exists(in: url, besides: trackIDs, isCancelled: isCancelled)
            }
            let chapterLocales = (try? await asset.load(.availableChapterLocales)) ?? []
            // It may also ask about the segments, and would replace the video that the other question is about.
            // Behind a panel, it would prevent the chosen video from being opened, or the folder from being used.
            while isAskingToQuit || isChoosingFile { try? await Task.sleep(for: .milliseconds(50)) }
            guard generation == loadGeneration else { return false }
            loadingURL = nil

            player.pause()
            // Its options were opened for the previous video while this one was loading.
            isExportSheetPresented = false
            // The same video, whose disk is back after it was disconnected: editing goes on.
            // The paths, as the URLs can encode the same name in different ways. The disk may be mounted
            // in another place now.
            let isSamePlace = self.url?.path == url.path || placeOnDisk != nil && self.placeOnDisk == placeOnDisk
            let isBack = self.asset == nil && isSamePlace && fileVersion != nil && self.fileVersion == fileVersion
            // Only now: the video can be opened, and edits made while it was loading count too.
            if hasSegmentsToLose, !isBack {
                isConfirmingDiscard = true
                defer { isConfirmingDiscard = false }
                guard await confirmDiscardingSegments(url), generation == loadGeneration else { return false }
            }
            // Even if its disk was only renamed, the video isn't at this URL anymore.
            if let volume, changedVolumes[earlierChanges...].contains(volume.path) {
                reportUnplayable(url)
                return false
            }

            keyframeTask?.cancel()

            self.asset = asset
            self.assetCopy = assetCopy
            self.url = url
            self.volume = volume
            self.fileVersion = fileVersion
            self.placeOnDisk = placeOnDisk
            self.duration = seconds
            self.assetDuration = cmDuration
            self.timescale = frameSource.timescale
            self.frameStepper = frameStepper
            self.frameRate = frameSource.frameRate
            self.mediaSummary = summary
            self.hasUnreadableSound = hasUnreadableSound
            self.isH264 = isH264
            self.hasTimecode = tracks.contains { $0.mediaType == .timecode }
            self.hasChapters = !chapterLocales.isEmpty
            setScanResult(KeyframeScanner.Result(keyframes: []))
            if isBack {
                // So is the folder, if it's on the same disk. Another one, such as a backup, may have the same name
                // and the same video. Exports still look for the folder's own disk then.
                let isOtherDisk = if let lostExportDisk, let placeOnDisk { lostExportDisk != placeOnDisk.disk } else { false }
                if !isOtherDisk, let volume, let folder = chosenExportFolder {
                    if isExportFolderDisconnected, let lostVolume, Self.isFile(folder, on: lostVolume) {
                        chosenExportFolder = Self.moved(folder, from: lostVolume, to: volume)
                    } else if isExportFolderDisconnected, Self.isFile(folder, on: volume) {
                        // It was on another disk, whose place this one has now.
                        chosenExportFolder = nil
                    }
                }
            } else {
                self.editingSession += 1
                self.chosenExportFolder = nil
                self.pendingSeek = nil
                self.playhead.time = 0
                self.nextColorIndex = 0
                self.segments = []
                addSegment(start: 0, end: seconds)
                self.settledSegments = self.segments
            }

            let item = AVPlayerItem(asset: asset)
            itemObservation = item.observe(\.status) { [weak self] item, _ in
                Task { @MainActor in
                    if item.status == .failed { self?.playbackFailed(of: item) } else { self?.finishEarlySeek() }
                }
            }
            failureObservation = NotificationCenter.default
                .publisher(for: AVPlayerItem.failedToPlayToEndTimeNotification, object: item)
                // May be posted on any thread. Without `@Sendable`, the app would crash there.
                .sink { @Sendable [weak self] _ in
                    Task { @MainActor in self?.playbackFailed(of: item) }
                }
            player.replaceCurrentItem(with: item)
            // The waiting seek may not be exact: the frames couldn't be looked up without the file.
            if isBack { startSeek(to: mediaTime(currentTime)) }

            // Again even if it's the same video: the disconnection may have interrupted the scan.
            scanKeyframes(asset: asset, track: videoTrack)
            return true
        } catch {
            guard generation == loadGeneration else { return false }
            var content = Content.some
            // Not looked for again: that could ask to connect to a server twice.
            if let foundURL { content = await knownContent(of: foundURL) }
            guard generation == loadGeneration else { return false }
            loadingURL = nil
            switch content {
            case .some: break
            case .none:
                reportError(EditorError.noContent(url.shownName).localizedDescription)
                return false
            case .probablyNone:
                reportError(EditorError.probablyNoContent(url.shownName).localizedDescription)
                return false
            }
            let underlying = (error as NSError).userInfo[NSUnderlyingErrorKey] as? NSError
            switch (error as? AVError)?.code {
            // Such as MKV, or a damaged file. The system only says "Cannot Open".
            case .fileFormatNotRecognized, .fileFailedToParse,
                 // The same for a transport stream.
                 .unknown where underlying?.code == Int(kAudioFileInvalidFileError):
                reportError(EditorError.unsupported(url.shownName).localizedDescription)
            default:
                reportError(error.localizedDescription)
            }
            return false
        }
    }

    /// The first enabled video track. A disabled one, such as chapter images, may come before it.
    private static func displayedVideoTrack(of asset: AVAsset) async throws -> AVAssetTrack? {
        try await MediaSummary.shownVideoTracks(in: asset.loadTracks(withMediaType: .video)).first
    }

    private func setScanResult(_ result: KeyframeScanner.Result) {
        keyframeTimes = frameStepper?.undoingRounding(of: result.keyframes) ?? result.keyframes
        damagedRanges = seconds(of: result.damaged)
        openKeyframes = result.openKeyframes.sorted()
        // Only once, as there can be tens of thousands. The times can differ due to rounding.
        var rest = openKeyframes[...]
        closedKeyframes = keyframeTimes.filter { time in
            rest = rest.drop { $0 < time - KeyframeScanner.roundingGap }
            return rest.first.map { $0 > time + KeyframeScanner.roundingGap } ?? true
        }
    }

    private func seconds(of ranges: [CMTimeRange]) -> [ClosedRange<Double>] {
        ranges.compactMap { range in
            let start = clamped(range.start.seconds), end = clamped(range.end.seconds)
            return start < end ? start...end : nil
        }
    }

    private func scanKeyframes(asset: AVAsset, track: AVAssetTrack) {
        keyframeScan = .scanning
        keyframeTask = Task {
            do {
                let found = try await scanForKeyframes(asset, track)
                guard !Task.isCancelled, asset === self.asset else { return }
                setScanResult(found)
                keyframeScan = .finished
            } catch let error as KeyframeScanner.IncompleteVideo {
                guard asset === self.asset else { return }
                setScanResult(error.found)
                keyframeScan = .incompleteVideo(missing: seconds(of: error.missing))
            } catch {
                // Editing still works without keyframes.
                guard asset === self.asset else { return }
                keyframeScan = .failed
            }
        }
    }

    // MARK: - Playback

    /// A disk was renamed, which usually changes where it's mounted, or disconnected: then `new` is nil.
    func volumeChanged(from old: URL, to new: URL?) {
        // Such as the startup disk, which stays where it is.
        guard new?.path != old.path else { return }
        changedVolumes.append(old.path)
        if let new {
            renamedVolumes.append((old, new))
            if !isExportFolderDisconnected, let folder = chosenExportFolder, Self.isFile(folder, on: old) {
                chosenExportFolder = Self.moved(folder, from: old, to: new)
            }
            // The player goes on with the file, but exports are saved next to this URL.
            if !isURLDisconnected, let url, Self.isFile(url, on: old) { self.url = Self.moved(url, from: old, to: new) }
        } else {
            if !isExportFolderDisconnected, let chosenExportFolder, Self.isFile(chosenExportFolder, on: old) {
                isExportFolderDisconnected = true
                lostExportDisk = old.path == volume?.path ? placeOnDisk?.disk : nil
            }
            if let url, Self.isFile(url, on: old) { isURLDisconnected = true }
        }
        guard old.path == volume?.path else { return }
        volume = new
        lostVolume = new == nil ? old : nil
        guard new == nil, let url else { return }
        // The player itself doesn't notice: its time goes on without a picture.
        releaseVideo()
        reportUnplayable(url)
    }

    private func rememberExportDisk() {
        exportDisk = exportFolder.map { folder in
            // Never cancelled: an export may still wait for it after the disk was renamed.
            Task { [findDisk] in try? await BlockingIO.runToEnd { findDisk(folder) } }
        }
    }

    /// Whether a file or folder is on the disk that is or was mounted at `volume`.
    private static func isFile(_ url: URL, on volume: URL) -> Bool {
        url.pathComponents.starts(with: volume.pathComponents)
    }

    /// Where a file or folder is after its disk was renamed. Others stay where they are.
    static func moved(_ url: URL, from old: URL, to new: URL) -> URL {
        guard isFile(url, on: old) else { return url }
        let newPath = new.pathComponents + url.pathComponents.dropFirst(old.pathComponents.count)
        return URL(fileURLWithPath: NSString.path(withComponents: newPath), isDirectory: url.hasDirectoryPath)
    }

    /// Lets go of everything that uses the file, which can't be read anymore even once its disk is
    /// back. The system refuses to open the file again before that. The segments and the time stay.
    private func releaseVideo() {
        // Its options can't be used anymore.
        isExportSheetPresented = false
        playhead.time = pauseAtPlayhead()
        // First, as `mediaTime` would look for the frame in the file.
        frameStepper = nil
        // Without a video the player would report its start. This seek waits until one is opened.
        pendingSeek = (UUID(), mediaTime(currentTime))
        keyframeTask?.cancel()
        keyframeTask = nil
        if isScanningKeyframes { keyframeScan = .failed }
        itemObservation = nil
        failureObservation = nil
        asset = nil
        assetCopy = nil
        player.replaceCurrentItem(with: nil)
    }

    /// Says so if there is none because its disk was disconnected.
    private func readableAsset() -> AVURLAsset? {
        if asset == nil, let url { reportUnplayable(url) }
        return asset
    }

    private func playbackFailed(of item: AVPlayerItem?) {
        // Another video may have been opened in the meantime.
        guard item === player.currentItem, let url else { return }
        // Its time would go on.
        player.pause()
        reportUnplayable(url)
    }

    private func reportUnplayable(_ url: URL) {
        // The same as after an export, so that it's only shown once.
        reportError(ExportError.unreadableVideo(url.shownName).localizedDescription)
    }

    func togglePlay() {
        // Playback couldn't be stopped behind the export options.
        guard canOpen, readableAsset() != nil else { return }
        if player.currentItem?.status == .failed {
            playbackFailed(of: player.currentItem)
        } else if player.timeControlStatus == .paused {
            // Interrupts a running seek, so playback never starts from an older position.
            // The last frame may be shorter than that.
            if currentTime >= duration - min(0.01, 0.5 / frameRate) {
                playhead.time = 0
                startSeek(to: mediaTime(0))
            } else if let pendingSeek {
                startSeek(to: pendingSeek.time)
            }
            player.play()
        } else {
            player.pause()
        }
    }

    /// The index of the first keyframe at or after `seconds`, or the number of keyframes if there's
    /// none. A binary search: this runs on every scrub, and all-intra video has only keyframes.
    private func keyframeIndex(from seconds: Double) -> Int {
        var low = 0, high = keyframes.count
        while low < high {
            let mid = (low + high) / 2
            if keyframes[mid] < seconds { low = mid + 1 } else { high = mid }
        }
        return low
    }

    /// The time on the video track's own time grid. `CMTime(seconds:preferredTimescale:)`
    /// truncates, which can land just before a frame and select the previous one.
    ///
    /// Edit lists can shift frames off that grid, so a time that means the start of a frame
    /// returns its exact time.
    func mediaTime(_ seconds: Double) -> CMTime {
        let tick = 1 / Double(timescale)
        let i = keyframeIndex(from: seconds - tick)
        if i < keyframes.count, keyframes[i] <= seconds + tick { return keyframeTimes[i] }

        let time = CMTime(value: CMTimeValue((seconds * Double(timescale)).rounded()), timescale: timescale)
        return CMTimeMinimum(frameStepper?.frameStart(at: time) ?? time, assetDuration)
    }

    func seek(to time: Double) {
        guard hasVideo else { return }
        let time = clamped(time)
        seek(to: mediaTime(time), seconds: time)
    }

    /// Lets a running seek finish first. Interrupting each seek with the next would show no
    /// frames of a slow video until the pointer stops or the key is released. Playback would
    /// go on from the older position though, or stop if that's the end.
    private func seek(to time: CMTime, seconds: Double) {
        playhead.time = seconds
        // Already on its way there, as when Home is held.
        if pendingSeek?.time == time { return }
        if pendingSeek == nil || player.timeControlStatus != .paused {
            startSeek(to: time)
        } else {
            pendingSeek?.time = time
        }
    }

    private func startSeek(to time: CMTime) {
        let id = UUID()
        pendingSeek = (id, time)
        // An item that isn't ready yet can't take a completion handler; see `finishEarlySeek`.
        guard player.currentItem?.status == .readyToPlay else {
            player.seek(to: time, toleranceBefore: .zero, toleranceAfter: .zero)
            return
        }
        player.seek(to: time, toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] _ in
            Task { @MainActor in
                // Another seek may have interrupted this one, and is then the one to wait for.
                guard let self, let pending = self.pendingSeek, pending.id == id else { return }
                if pending.time == time {
                    self.pendingSeek = nil
                } else {
                    self.startSeek(to: pending.time)
                }
            }
        }
    }

    /// Repeats a seek made before the item was ready, to learn when it finishes.
    private func finishEarlySeek() {
        guard let pendingSeek, player.currentItem?.status == .readyToPlay else { return }
        startSeek(to: pendingSeek.time)
    }

    func seek(by delta: Double) {
        seek(to: pauseAtPlayhead() + delta)
    }

    /// Pauses and returns where playback was. Once paused, `exactTime` may be out of date.
    private func pauseAtPlayhead() -> Double {
        let time = exactTime
        player.pause()
        return time
    }

    func scrub(to time: Double) {
        player.pause()
        seek(to: time)
    }

    func stepFrame(_ count: Int) {
        guard readableAsset() != nil, let frameStepper else { return }
        let start = pauseAtPlayhead()
        // Seeks to the exact time: edit lists can shift frames off the grid of `mediaTime`.
        let time = frameStepper.time(from: mediaTime(start), by: count)
        seek(to: time, seconds: time.seconds)
    }

    func jumpToKeyframe(forward: Bool) {
        guard hasVideo else { return }
        let time = exactTime
        let epsilon = 0.0005
        let target = forward
            ? keyframes.first { $0 > time + epsilon }
            : keyframes.last { $0 < time - epsilon }
        guard let target else { beep(); return }
        player.pause()
        seek(to: target)
    }

    func jumpToSelectedEdge(start: Bool) {
        guard let segment = selectedSegment else { return }
        player.pause()
        seek(to: start ? segment.start : segment.end)
    }

    /// Also selects the segment. Does nothing if it's gone.
    func jumpToEnd(of id: Segment.ID) {
        guard segment(id) != nil else { return }
        selectSegment(id, seek: false)
        jumpToSelectedEdge(start: false)
    }

    // MARK: - Segments

    @discardableResult
    private func addSegment(start: Double, end: Double) -> Segment {
        sortSegments()
        let i = segments.firstIndex { $0.start > start } ?? segments.endIndex
        // Side by side, two segments of the same color would look like one. Segments that touch or
        // overlap the new one aren't always next to it in the list.
        let nearby = segments[..<i].suffix(1) + segments[i...].prefix(1)
            + segments.filter { $0.start <= end && $0.end >= start }
        let colors = Set(nearby.map(\.color))
        // If they use all the colors, one has to repeat.
        let colorIndex = (nextColorIndex..<nextColorIndex + Segment.palette.count)
            .first { !colors.contains(Segment.palette[$0 % Segment.palette.count]) } ?? nextColorIndex
        nextColorIndex = colorIndex + 1
        let segment = Segment(start: start, end: end, colorIndex: colorIndex)
        segments.insert(segment, at: i)
        selectedSegmentID = segment.id
        return segment
    }

    func addSegment() {
        guard canEdit else { return }
        let start = exactTime
        // Up to the next segment. If that's too close, going on past it would cover it.
        let end = segments.map(\.start).filter { $0 > start + 1 / Double(timescale) }.min() ?? duration
        guard isLongEnough(from: start, to: end) else { beep(); return }
        addSegment(start: start, end: end)
    }

    func setStart() {
        guard canEdit else { return }
        guard let i = selectedIndex else { addSegment(); return }
        let t = exactTime
        guard isLongEnough(from: t, to: segments[i].end) else { beep(); return }
        segments[i].start = t
        sortSegments()
    }

    func setEnd() {
        guard canEdit else { return }
        guard let i = selectedIndex else { beep(); return }
        let t = exactTime
        guard isLongEnough(from: segments[i].start, to: t) else { beep(); return }
        segments[i].end = t
    }

    func splitSelectedSegment() {
        guard canEdit else { return }
        guard let i = selectedIndex else { beep(); return }
        let t = exactTime
        let original = segments[i]
        guard isLongEnough(from: original.start, to: t), isLongEnough(from: t, to: original.end) else {
            beep(); return
        }
        segments[i].end = t
        let second = addSegment(start: t, end: original.end)
        setEnabled(original.isEnabled, for: second.id)
    }

    func deleteSelectedSegment() {
        guard canEdit else { return }
        guard let selectedSegmentID else { beep(); return }
        deleteSegment(selectedSegmentID)
    }

    /// Does nothing if the segment is gone, such as when another video was opened meanwhile.
    func deleteSegment(_ id: Segment.ID) {
        guard canEdit, let i = index(of: id) else { return }
        segments.remove(at: i)
        guard id == selectedSegmentID else { return }
        selectedSegmentID = segments.isEmpty ? nil : segments[min(i, segments.count - 1)].id
    }

    /// Includes the segment in the export, or excludes it. Does nothing if it's gone.
    func setEnabled(_ isEnabled: Bool, for id: Segment.ID) {
        guard canEdit, let i = index(of: id) else { return }
        segments[i].isEnabled = isEnabled
    }

    func toggleSelectedSegment() {
        guard canEdit else { return }
        guard let i = selectedIndex else { beep(); return }
        segments[i].isEnabled.toggle()
    }

    func selectSegment(_ id: Segment.ID?, seek shouldSeek: Bool) {
        // It may have been deleted since the click began.
        if let id, segment(id) == nil { return }
        selectedSegmentID = id
        if shouldSeek, let id, let segment = segment(id) {
            player.pause()
            seek(to: segment.start)
        }
    }

    func moveEdge(of id: Segment.ID, start: Double? = nil, end: Double? = nil) {
        guard canEdit, let i = index(of: id) else { return }
        // An edge that is already past its limit stays put, instead of being pushed out.
        if let start {
            let latest = max(segments[i].start, latestStart(to: segments[i].end))
            segments[i].start = min(max(0, start), latest)
        }
        if let end {
            let earliest = min(segments[i].end, earliestEnd(from: segments[i].start))
            segments[i].end = max(min(duration, end), earliest)
        }
    }

    /// Puts the list back in order after a start moved. While an edge is dragged this waits
    /// for the end of the drag, so rows don't jump around.
    func sortSegments() {
        // Skip when already in order: sorting in place publishes a change even if nothing moved.
        guard zip(segments, segments.dropFirst()).contains(where: { $0.start > $1.start }) else { return }
        revealCount += 1
        segments.sort { $0.start < $1.start }
    }

    // MARK: - Keyboard

    /// Returns true when the key was consumed. Holding a key down repeats only navigation:
    /// edits can't be undone.
    func handleKey(_ event: NSEvent) -> Bool {
        guard canEdit else { return false }
        let mods = event.modifierFlags.intersection([.command, .option, .control, .shift])
        if mods.contains(.command) || mods.contains(.control) { return false }
        if event.isGlobeShortcut { return false }
        let characters = KeyboardLayout.shortcutCharacters(for: event)
        // Before ruling out Option: some keyboards, such as German ones, need it for brackets.
        switch mods.contains(.option) ? event.characters : characters {
        case "[": jumpToSelectedEdge(start: true); return true
        case "]": jumpToSelectedEdge(start: false); return true
        default: break
        }
        if mods.contains(.option) { return false }
        let shift = mods.contains(.shift)
        func once(_ action: () -> Void) -> Bool {
            if !event.isARepeat { action() }
            return true
        }

        switch event.keyCode {
        case 49: return once(togglePlay)                                 // Space
        case 123: shift ? seek(by: -1) : stepFrame(-1); return true       // ←
        case 124: shift ? seek(by: 1) : stepFrame(1); return true         // →
        case 126: jumpToKeyframe(forward: false); return true             // ↑
        case 125: jumpToKeyframe(forward: true); return true              // ↓
        case 115: seek(to: 0); return true                                // Home
        case 119: seek(to: duration); return true                         // End
        case 51, 117: return once(deleteSelectedSegment)                  // Delete, Forward Delete
        default: break
        }

        switch characters?.lowercased() {
        case "i": return once(setStart)
        case "o": return once(setEnd)
        case "n", "+": return once { addSegment() }
        case "s": return once(splitSelectedSegment)
        case "e": return once(toggleSelectedSegment)
        default: return false
        }
    }

    // MARK: - Snapshot

    func saveSnapshot() {
        guard canSaveSnapshot, let asset = readableAsset(), let url else { return }
        player.pause()
        // Before the panel, as another video may be opened behind it.
        let frame = snapshotFrame(at: snapshotTime)
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.png, .jpeg]
        panel.directoryURL = url.deletingLastPathComponent()
        panel.nameFieldStringValue = Self.snapshotName(for: url, at: frame.time)
        guard panel.runModal() == .OK, let output = panel.url else { return }

        saveSnapshot(of: asset, frame, to: output)
    }

    func snapshotFrame(at time: CMTime) -> SnapshotReader.Frame { .init(at: time, in: frameStepper) }

    /// The name to suggest. The panel shows and expects a slash where the name on disk has a colon.
    static func snapshotName(for video: URL, at time: CMTime) -> String {
        // Fits everywhere, as another folder can be chosen.
        Exporter.fileName(video.deletingPathExtension().shownName,
                          suffix: "-\(TimeFormat.fileStamp(time.seconds)).png", isOnNetwork: true)
    }

    /// Counts as being saved right away, so that quitting can't miss it.
    @discardableResult
    func saveSnapshot(of asset: AVAsset, _ frame: SnapshotReader.Frame, to output: URL) -> Task<Void, Never> {
        let previous = snapshotTasks[output]
        unsavedSnapshots += 1
        let task = Task {
            await saveSnapshot(of: asset, frame, to: output, after: previous)
            // Even if this one failed, as the next one only waits for this task.
            await previous?.value
            unsavedSnapshots -= 1
            if !isSavingSnapshots { snapshotTasks = [:] }
        }
        snapshotTasks[output] = task
        return task
    }

    /// Waits for `previous`, which saves an older frame in the same file, so that it can't replace this one.
    private func saveSnapshot(of asset: AVAsset, _ frame: SnapshotReader.Frame, to output: URL,
                              after previous: Task<Void, Never>?) async {
        do {
            let image = try await SnapshotReader.image(of: asset, frame)
            await previous?.value
            try await BlockingIO.run { [writeSnapshot] _ in
                let rep = NSBitmapImageRep(cgImage: image)
                let isPNG = output.pathExtension.lowercased() == "png"
                guard let data = rep.representation(using: isPNG ? .png : .jpeg,
                                                    properties: isPNG ? [:] : [.compressionFactor: 0.95])
                else { throw CocoaError(.fileWriteUnknown) }
                try writeSnapshot(data, output)
            }
        } catch {
            reportError(error.localizedDescription)
        }
    }

    // MARK: - Errors

    /// Shows an error, after those that haven't been dismissed yet.
    private func reportError(_ message: String, savedFiles: [URL] = []) {
        let report = ErrorReport(message: message, savedFiles: savedFiles)
        // Trying the same thing again doesn't repeat the message.
        if !errors.contains(report) { errors.append(report) }
    }

    /// Goes on to the next one, if any.
    func dismissError() {
        if !errors.isEmpty { errors.removeFirst() }
    }

    // MARK: - Export

    /// What an export of only this segment contains.
    func exportRange(for segment: Segment, cutMode: CutMode) -> CMTimeRange {
        startingWithPicture(range(for: segment, cutMode: cutMode))
    }

    /// What an export of these segments, sorted by start, contains.
    private func exportRanges(of segments: [Segment], mode: ExportMode, cutMode: CutMode) -> [CMTimeRange] {
        startingWithPictures(rangesAsMarked(of: segments, mode: mode, cutMode: cutMode), mode: mode)
    }

    private func rangesAsMarked(of segments: [Segment], mode: ExportMode, cutMode: CutMode) -> [CMTimeRange] {
        mode == .merge ? mergeAsMarked(segments, cutMode: cutMode).ranges
            : segments.map { range(for: $0, cutMode: cutMode) }
    }

    private func startingWithPictures(_ ranges: [CMTimeRange], mode: ExportMode) -> [CMTimeRange] {
        var previousEnd = CMTime.zero
        return ranges.map { range in
            defer { if mode == .merge { previousEnd = range.end } }
            return startingWithPicture(range, previousEnd: previousEnd)
        }
    }

    /// Starts a few frames earlier if the first ones would be left out; see `FrameStepper.exportableStart`.
    /// But not before `previousEnd`, where the previous range of a merge ends, if that is earlier: the frames up
    /// to there would play twice, while a range that goes right on needs no other start.
    private func startingWithPicture(_ range: CMTimeRange, previousEnd: CMTime = .zero) -> CMTimeRange {
        guard var start = exportableStart(at: range.start), start < range.start else { return range }
        if previousEnd <= range.start { start = max(start, previousEnd) }
        return CMTimeRange(start: start, end: range.end)
    }

    private func exportableStart(at time: CMTime) -> CMTime? {
        if let known = exportableStarts[time] { return known }
        let start = frameStepper?.exportableStart(at: time)
        exportableStarts[time] = start
        return start
    }

    /// Whether some segments start a few frames before the keyframe or the marked start; see `startingWithPicture`.
    func startsSomeEarlier(mode: ExportMode, cutMode: CutMode) -> Bool {
        let ranges = rangesAsMarked(of: enabledSegments, mode: mode, cutMode: cutMode)
        return zip(startingWithPictures(ranges, mode: mode), ranges).contains { $0.start < $1.start }
    }

    private func range(for segment: Segment, cutMode: CutMode) -> CMTimeRange {
        var start = mediaTime(segment.start)
        if cutMode == .keyframe, let keyframe = keyframe(before: segment.start) { start = keyframe }
        return CMTimeRange(start: start, end: mediaTime(segment.end))
    }

    /// The last keyframe at or before `seconds`, give or take rounding. None if some of the video is
    /// missing in between, as an export from there would fail.
    private func keyframe(before seconds: Double) -> CMTime? {
        let tolerance = 0.0005, latest = seconds + tolerance
        let next = keyframeIndex(from: latest.nextUp)
        guard next > 0 else { return nil }
        let earliestEnd = keyframes[next - 1] + tolerance
        let isCutOff = missingRanges.contains { $0.upperBound > earliestEnd && $0.upperBound <= latest }
        return isCutOff ? nil : keyframeTimes[next - 1]
    }

    /// Whether a keyframe cut would start some segments in the middle of a GOP, because an edit list
    /// hides the keyframe that their first frame needs, or the video is incomplete after it. Precise
    /// cuts make such edit lists.
    var hasSegmentsWithoutKeyframe: Bool {
        guard areKeyframesKnown,
              let firstFrame = frameStepper?.firstFrame?.seconds else { return false }
        // A segment that starts before the video track does needs none until the first frame.
        return enabledSegments.contains { keyframe(before: max($0.start, firstFrame)) == nil }
    }

    /// What a merged export joins, and how that differs from what was marked.
    struct Merge {
        var ranges: [CMTimeRange]
        /// How much between the segments still plays, in seconds.
        var keptBetweenSegments: Double = 0
        /// A keyframe cut starts some segments where marked, as moving them back would repeat frames.
        var startsSomeWhereMarked = false
    }

    /// `segments` must be sorted by start.
    ///
    /// A keyframe cut can move a start back into an earlier range. If that's the previous one and
    /// nothing before it lasts longer, the two are joined, so that nothing plays twice. Otherwise
    /// the later one starts where marked instead. Parts that the user made overlap still play once
    /// for each segment.
    func merge(_ segments: [Segment], cutMode: CutMode) -> Merge {
        var merge = mergeAsMarked(segments, cutMode: cutMode)
        merge.ranges = startingWithPictures(merge.ranges, mode: .merge)
        return merge
    }

    private func mergeAsMarked(_ segments: [Segment], cutMode: CutMode) -> Merge {
        guard cutMode == .keyframe else {
            return Merge(ranges: segments.map { range(for: $0, cutMode: cutMode) })
        }
        var merge = Merge(ranges: [])
        for segment in segments {
            let range = range(for: segment, cutMode: .keyframe)
            let markedStart = mediaTime(segment.start)
            // A keyframe just after the marked start counts too, but leaves no gap.
            let earliestStart = min(range.start, markedStart)
            let latestEnd = merge.ranges.map(\.end).max() ?? .zero
            if let last = merge.ranges.last, last.end == latestEnd, earliestStart <= last.end,
               last.end <= markedStart {
                // Keep the start: moving it back could repeat a range before the last one.
                merge.ranges[merge.ranges.count - 1] = CMTimeRange(start: last.start, end: range.end)
                merge.keptBetweenSegments += (markedStart - last.end).seconds
            } else if range.start < markedStart, range.start < latestEnd {
                merge.ranges.append(CMTimeRange(start: markedStart, end: range.end))
                merge.startsSomeWhereMarked = true
            } else {
                if !merge.ranges.isEmpty { merge.keptBetweenSegments += (markedStart - earliestStart).seconds }
                merge.ranges.append(range)
            }
        }
        return merge
    }

    /// The most that plays before the marked start of a segment after a keyframe cut, but not after a precise
    /// one, in seconds. In a merge, only before the first segment; `keptBetweenSegments` has the rest.
    func longestLeadIn(mode: ExportMode) -> Double {
        let segments = mode == .merge ? Array(enabledSegments.prefix(1)) : enabledSegments
        let leadIns = segments.map {
            exportRange(for: $0, cutMode: .precise).start - exportRange(for: $0, cutMode: .keyframe).start
        }
        return max(0, leadIns.map(\.seconds).max() ?? 0)
    }

    /// Why an export with these options would leave out the video's timecode, or nil if it has none
    /// or keeps it.
    func timecodeLoss(mode: ExportMode, container: ContainerFormat, cutMode: CutMode) -> TimecodeLoss? {
        guard hasTimecode, let url else { return nil }
        let merged = mode == .merge ? merge(enabledSegments, cutMode: cutMode).ranges : []
        return Exporter.timecodeLoss(merging: merged, fileType: Exporter.fileType(for: container, source: url).0)
    }

    /// Whether an export in this format would leave out chapters that the video has.
    func losesChapters(container: ContainerFormat) -> Bool {
        guard hasChapters, let url else { return false }
        return !Exporter.keepsChapters(in: Exporter.fileType(for: container, source: url).0)
    }

    enum PlaybackOnMac {
        case plays, mayNotPlay
        /// The keyframes of an H.264 video aren't known yet, or couldn't be read.
        case unknown
    }

    /// Whether macOS may show hardly any picture from an export with these options, although it's complete: its
    /// decoder can't get over the open keyframes of some H.264 videos unless it starts at another keyframe.
    func playbackOnMac(mode: ExportMode, cutMode: CutMode) -> PlaybackOnMac {
        if isH264, !areKeyframesKnown { return .unknown }
        guard !openKeyframes.isEmpty else { return .plays }
        let tolerance = KeyframeScanner.roundingGap
        var ranges = exportRanges(of: enabledSegments, mode: mode, cutMode: cutMode)
        if mode == .merge {
            // Where one goes right on after another, playback does too.
            ranges = ranges.reduce(into: []) { joined, range in
                if let last = joined.last, last.end == range.start {
                    joined[joined.count - 1] = CMTimeRange(start: last.start, end: range.end)
                } else {
                    joined.append(range)
                }
            }
        }
        let mayNotPlay = ranges.contains { range in
            // The sound may start before the video.
            let firstShown = max(range.start, frameStepper?.firstFrame ?? .zero)
            let start = closedKeyframes.last { $0 <= firstShown + tolerance }
            if let start, firstShown <= start + tolerance { return false }
            // Its time can be rounded differently from the end, but only a little: one tick later, its frame is in the export.
            let end = range.end - CMTime(value: 1, timescale: timescale)
            return openKeyframes.contains { $0 > (start ?? .negativeInfinity) && $0 < end }
        }
        return mayNotPlay ? .mayNotPlay : .plays
    }

    func presentExportSheet() {
        restoreWindows()
        // Such as an alert. The options might never be shown, but everything would wait for them.
        // Between two errors, no alert is open for a moment.
        guard errors.isEmpty, !NSApp.windows.contains(where: { $0.attachedSheet != nil }) else { beep(); return }
        guard canExport, readableAsset() != nil else { return }
        // It couldn't be stopped behind the sheet.
        player.pause()
        exportableStarts = [:]
        isExportSheetPresented = true
    }

    func export(with options: ExportOptions) {
        // Another video may have closed the options, or be asking about the segments, while the button was pressed.
        guard isExportSheetPresented, !isBusy else { return }
        guard let asset = readableAsset(), let url else { return }
        // An edge may still be dragged. The list would only be sorted afterwards, and errors name its rows.
        sortSegments()
        let selected = enabledSegments
        guard !selected.isEmpty else {
            reportError(ExportError.nothingToExport.localizedDescription)
            return
        }
        player.pause()
        isExportSheetPresented = false

        let (fileType, ext) = Exporter.fileType(for: options.container, source: url)
        let baseName = url.deletingPathExtension().lastPathComponent
        // As in the list.
        let numbers = selected.map { (index(of: $0.id) ?? 0) + 1 }
        exportableStarts = [:]
        let ranges = exportRanges(of: selected, mode: options.mode, cutMode: options.cutMode)

        /// Not on the main thread: if the folder's volume doesn't respond, this waits for it.
        func freeName(in folder: FollowedItem, suffix: String) async throws -> String {
            try await BlockingIO.run { [findUniqueURL] _ in
                findUniqueURL(folder.url, baseName, suffix, ext).lastPathComponent
            }
        }

        let findingDisk = options.folder == exportFolder ? exportDisk : nil
        loadGeneration += 1
        loadingURL = nil
        renamedVolumes = []
        exportSoundNote = nil
        exportPictureNote = nil
        isExporting = true
        exportProgress.fraction = 0
        // Not that of the last export until the folder's disk responds.
        exportStatus = String(localized: "Exporting…")
        // Nobody may use the Mac during a long export. Its display can still turn off.
        let activity = ProcessInfo.processInfo.beginActivity(options: .userInitiated, reason: exportActivityReason)
        exportTask = Task {
            defer {
                ProcessInfo.processInfo.endActivity(activity)
                isExporting = false
                isCancellingExport = false
            }
            var outputs: [URL] = []
            var savedRanges: [CMTimeRange] = []
            var earlySound: [CMTimeRange] = []
            var earlyFrame: CMTime?
            var lostPictures: [CMTime] = []
            var failures = ExportFailures()
            var isCancelled = false
            var usedFolder: FollowedItem?
            do {
                // Their disks may be renamed during the export.
                let (video, folder) = try await BlockingIO.run { _ in (FollowedItem(url), FollowedItem(options.folder)) }
                // It may not have responded yet. Cancelling ends the wait at once.
                let disk = try await BlockingIO.run(givingUpAfter: .zero) { await findingDisk?.value }
                /// Another disk may have a folder with the same name, and take the place even during the export.
                let checkDisk = { @Sendable [findDisk] (place: URL) in
                    guard disk == nil || findDisk(place) == disk else {
                        throw ExportError.folderNotFound(options.folder.shownName)
                    }
                }
                try await BlockingIO.run { _ in try folder.whereItIs(checkDisk) }
                usedFolder = folder
                // Not after the export: the video's disk may no longer respond by then.
                earlySound = try await BlockingIO.run(givingUpAfter: .zero) {
                    await Exporter.soundThatMayPlayEarly(in: asset)
                }
                switch options.mode {
                case .separate:
                    for (i, range) in ranges.enumerated() {
                        exportStatus = String(localized: "Exporting segment \(i + 1) of \(ranges.count)…")
                        let (start, end) = (selected[i].start, selected[i].end)
                        let stamp = "-\(TimeFormat.fileStamp(start))-\(TimeFormat.fileStamp(end))"
                        let name = try await freeName(in: folder, suffix: stamp)
                        let count = Double(ranges.count)
                        do {
                            let saved = try await BlockingIO.run(givingUpAfter: cancelLimit) { [makeWorkFolder] in
                                try await Exporter.export(asset: asset, source: video, timeRange: range, to: folder,
                                                          name: name, suffix: stamp, fileType: fileType,
                                                          checkFolder: checkDisk, makeWorkFolder: makeWorkFolder) { p in
                                    Task { @MainActor in self.exportProgress.fraction = (Double(i) + p) / count }
                                }
                            }
                            outputs.append(saved)
                            let lost = await self.lostPictures(in: saved, ranges: [range], of: asset)
                            lostPictures += lost ?? []
                            savedRanges.append(range)
                            // Otherwise it may have to be cut in another way.
                            if lost?.isEmpty == true { settledSegments.append(selected[i]) }
                        } catch where !Task.isCancelled && Exporter.mayOnlyAffectOneRange(error) {
                            failures.add(error.localizedDescription, segment: numbers[i])
                        }
                    }
                case .merge:
                    if selected.count > 1 { exportStatus = String(localized: "Merging \(selected.count) segments…") }
                    let suffix = "-cut"
                    let name = try await freeName(in: folder, suffix: suffix)
                    let saved = try await BlockingIO.run(givingUpAfter: cancelLimit) { [makeWorkFolder, assetCopy, cutPlacements] in
                        try await Exporter.exportMerged(asset: asset, copy: assetCopy, source: video, ranges: ranges,
                                                        to: folder, name: name, suffix: suffix, fileType: fileType,
                                                        placements: cutPlacements,
                                                        checkFolder: checkDisk, makeWorkFolder: makeWorkFolder) { p in
                            Task { @MainActor in self.exportProgress.fraction = p }
                        }
                    }
                    outputs.append(saved.url)
                    let lost = await self.lostPictures(in: saved.url, ranges: ranges, of: asset)
                    lostPictures += lost ?? []
                    savedRanges = ranges
                    earlyFrame = saved.earlyFrame
                    // Otherwise they may have to be exported again, as separate files or cut in another way.
                    if earlyFrame == nil, lost?.isEmpty == true { settledSegments += selected }
                }
            } catch where error is CancellationError || Task.isCancelled {
                // A cancelled step may throw its own error rather than CancellationError.
                isCancelled = true
            } catch {
                // The remaining segments weren't tried.
                failures.add(error.localizedDescription, segment: nil)
            }
            // The first ones may have been saved before the disk was renamed.
            if let folder = usedFolder?.lastKnownURL {
                outputs = outputs.map { folder.appendingPathComponent($0.lastPathComponent) }
                // Those up to the one that brought the folder there. An earlier one can be about another
                // disk that had the same name.
                if let last = renamedVolumes.lastIndex(where: { Self.isFile(folder, on: $0.new) }) {
                    renamedVolumes.removeFirst(last + 1)
                }
            }
            if Exporter.overlap(earlySound, savedRanges) {
                exportSoundNote = String(localized: "Where this video was slowed down, the sound may play slightly too early.")
            }
            if !lostPictures.isEmpty {
                let times = Self.list(ofTimes: lostPictures.map(\.seconds))
                exportPictureNote = String(localized: "This video is damaged, and macOS couldn't export all of its pictures. From around \(times) in this video, the picture stands still until the end of the segment.",
                                           comment: "After an export: one or more times such as 00:01:02.345.")
            }
            if !failures.isEmpty {
                let message = failures.message(exported: outputs.count, of: ranges.count, isCancelled: isCancelled)
                reportError(withExportNotes(message), savedFiles: outputs)
            } else if !isCancelled {
                exportResult = if let earlyFrame {
                    .finishedWithEarlyFrame(outputs[0], at: earlyFrame.seconds)
                } else {
                    .finished(outputs)
                }
            } else if !outputs.isEmpty {
                exportResult = .cancelled(outputs, segmentCount: ranges.count)
            }
        }
    }

    /// Each time once, but only the first ones if there are many.
    static func list(ofTimes times: [Double]) -> String {
        var shown: [String] = []
        for time in times.lazy.map(TimeFormat.string) where shown.count <= mostListed && !shown.contains(time) {
            shown.append(time)
        }
        return firstOnes(of: shown) ?? shown.formatted(.list(type: .and))
    }

    /// The message about an export, with the notes on its sound and pictures if there are any.
    func withExportNotes(_ message: String) -> String {
        [message, exportPictureNote, exportSoundNote].compactMap(\.self).joined(separator: "\n\n")
    }

    /// Empty if this can't be found out: the file is saved already. So cancelling the export doesn't stop this,
    /// but it may only take as long as cleaning up then. Nil if that wasn't enough.
    private func lostPictures(in file: URL, ranges: [CMTimeRange], of asset: AVAsset) async -> [CMTime]? {
        try? await BlockingIO.run(givingUpAfter: cancelLimit, cancelsAtOnce: false) {
            (try? await TransportStream.lostPictures(in: AVURLAsset(url: file), ranges: ranges, of: asset)) ?? []
        }
    }

    func cancelExport() {
        isCancellingExport = isExporting
        exportTask?.cancel()
    }

    /// Cancels the export and waits until its unfinished file is cleaned up and all snapshots are
    /// saved, but no longer than `limit`: their volumes may not respond.
    func finishForQuitting(within limit: Duration) async {
        isQuitting = true
        // A video that is still being opened could ask about the segments once more.
        loadGeneration += 1
        loadingURL = nil
        // Its Export button would still start one.
        isExportSheetPresented = false
        cancelExport()
        // The time that the Mac sleeps doesn't count.
        let deadline = SuspendingClock.now + limit
        while isExporting || isSavingSnapshots, SuspendingClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(50))
        }
    }

    func reveal(_ urls: [URL]) {
        NSWorkspace.shared.activateFileViewerSelecting(currentPlaces(of: urls))
    }

    /// Where exported files are now. Their disk may have been renamed while the message about them was open,
    /// which doesn't show any changes.
    func currentPlaces(of urls: [URL]) -> [URL] {
        renamedVolumes.reduce(urls) { urls, volume in
            urls.map { Self.moved($0, from: volume.old, to: volume.new) }
        }
    }
}
