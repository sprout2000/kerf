@preconcurrency import AVFoundation

enum ExportMode: String, CaseIterable, Identifiable {
    case separate, merge
    var id: String { rawValue }
}

enum ContainerFormat: String, CaseIterable, Identifiable {
    case source, mov, mp4
    var id: String { rawValue }
}

enum CutMode: String, CaseIterable, Identifiable {
    /// Start of each segment snaps back to the previous keyframe. Most compatible.
    case keyframe
    /// Exact start; frames before it are hidden with an edit list.
    case precise
    var id: String { rawValue }
}

struct ExportOptions {
    var mode: ExportMode
    var container: ContainerFormat
    var cutMode: CutMode
    var folder: URL
}

/// Why an export leaves out the timecode of a video.
enum TimecodeLoss {
    /// The merged segments leave gaps or overlap, so it would be wrong from there on.
    case gapsOrOverlaps
    /// Only QuickTime files keep it.
    case format
}

enum ExportError: LocalizedError {
    case sessionUnavailable
    case unsupportedFileType(AVFileType)
    case failed
    case nothingToExport
    /// The video has a gap in all of its tracks there.
    case noPictureOrSound
    case folderNotFound(String)
    /// Frames or sound to be exported are missing from the file.
    case incompleteVideo
    /// Only timecode or chapters to be exported are missing from the file. MP4 files don't have these anyway.
    case incompleteTimecodeOrChapters
    /// Only timecode to be exported is missing from the file, and the video doesn't fit MP4. Merges with gaps
    /// leave it out.
    case incompleteTimecode
    /// The system exported the wrong frames, or none, as a part of the video plays at a changed speed.
    case changedSpeed
    /// The system left out frames that others need, as a range starts between two keyframes; see `LostReferences`.
    case startsBetweenKeyframes
    /// The file of the video with this name can't be read.
    case unreadableVideo(String)

    var errorDescription: String? {
        switch self {
        case .sessionUnavailable:
            return String(localized: "This video can't be exported without re-encoding.")
        case .unsupportedFileType(let type):
            let format = type == .mp4 ? "MP4" : type == .m4v ? "M4V" : type.rawValue
            return String(localized: "The streams in this video can't be written to \(format) without re-encoding. Try MOV instead.")
        case .failed:
            return String(localized: "The export failed.")
        case .nothingToExport:
            return String(localized: "There are no enabled segments to export.")
        case .noPictureOrSound:
            return String(localized: "The selected part of this video has neither picture nor sound, so there's nothing to export.")
        case .folderNotFound(let name):
            return String(localized: "The folder “\(name)” can't be found. It may have been moved or renamed. Choose where to save again.")
        case .incompleteVideo:
            return String(localized: "Part of this video is missing from its file, so it can't be exported. The file may be damaged, or its download may have stopped early. Segments that leave out the missing part can still be exported.")
        case .incompleteTimecodeOrChapters:
            return String(localized: "The timecode or chapters of this video are missing from its file, so it can't be exported in this format. Try MP4 instead, which leaves them out.")
        case .incompleteTimecode:
            return String(localized: "The timecode of this video is missing from its file, so it can't be exported as it is. If you merge several segments with gaps between them into one file, it's exported without the timecode. If that doesn't work, choose a precise cut or widen the gaps.")
        case .changedSpeed:
            return String(localized: "Part of this video plays faster or slower than it was recorded, and macOS can't export it correctly without re-encoding. Segments that leave out this part can still be exported.")
        case .startsBetweenKeyframes:
            return String(localized: "Because of how this video was encoded, macOS can't export it correctly from between two keyframes. Choose a keyframe cut once the keyframes have been scanned, or start the segment at a keyframe.")
        case .unreadableVideo(let name):
            return String(localized: "“\(name)” can no longer be played. Its disk may have been disconnected, or the file may be damaged.")
        }
    }
}

/// Lossless (stream-copy) export built on AVAssetExportSession's passthrough preset.
enum Exporter {
    /// Whether other ranges of the same video may still be exported to the same folder after this error.
    static func mayOnlyAffectOneRange(_ error: Error) -> Bool {
        switch error {
        case ExportError.incompleteVideo, ExportError.incompleteTimecodeOrChapters, ExportError.incompleteTimecode,
             ExportError.noPictureOrSound, ExportError.changedSpeed, ExportError.startsBetweenKeyframes, ExportError.failed: return true
        case let error as AVError: return error.code != .diskFull
        default: return false
        }
    }

    static func fileType(for container: ContainerFormat, source: URL) -> (AVFileType, String) {
        switch container {
        case .mov: return (.mov, "mov")
        case .mp4: return (.mp4, "mp4")
        case .source:
            switch source.pathExtension.lowercased() {
            case "mp4": return (.mp4, "mp4")
            case "m4v": return (.m4v, "m4v")
            default: return (.mov, "mov")
            }
        }
    }

    /// `name` plus `suffix`, with `name` shortened if needed. File names hold 255 UTF-16 units, but only
    /// 255 bytes on many network drives, where “あ” takes three. Either is counted after Foundation has
    /// decomposed characters such as “が” into two.
    static func fileName(_ name: String, suffix: String, isOnNetwork: Bool) -> String {
        func length(_ s: String) -> Int {
            let decomposed = s.decomposedStringWithCanonicalMapping
            return isOnNetwork ? decomposed.utf8.count : decomposed.utf16.count
        }
        var name = name
        while !name.isEmpty, length(name) + length(suffix) > 255 { name.removeLast() }
        return name + suffix
    }

    private static func isOnNetwork(_ folder: URL) -> Bool {
        let values = try? folder.resolvingSymlinksInPath().resourceValues(forKeys: [.volumeIsLocalKey])
        return values?.volumeIsLocal == false
    }

    @Sendable static func uniqueURL(in folder: URL, baseName: String, suffix: String = "", ext: String) -> URL {
        let isOnNetwork = isOnNetwork(folder)
        func candidate(_ suffix: String) -> URL {
            folder.appendingPathComponent(fileName(baseName, suffix: "\(suffix).\(ext)", isOnNetwork: isOnNetwork))
        }
        var url = candidate(suffix)
        var n = 2
        // Unlike `fileExists`, this also finds a symbolic link whose target is missing.
        while (try? FileManager.default.attributesOfItem(atPath: url.path)) != nil {
            url = candidate("\(suffix) \(n)")
            n += 1
        }
        return url
    }

    /// Why a file of this type would have no timecode, or nil if it keeps it. `ranges` are those
    /// joined in one file, if any.
    static func timecodeLoss(merging ranges: [CMTimeRange], fileType: AVFileType) -> TimecodeLoss? {
        // This comes first: choosing QuickTime wouldn't keep the timecode then either.
        if hasGapsOrOverlaps(ranges) { return .gapsOrOverlaps }
        return fileType == .mov ? nil : .format
    }

    /// The system leaves chapter tracks out of MP4 files without an error, though not of M4V files.
    static func keepsChapters(in fileType: AVFileType) -> Bool { fileType != .mp4 }

    private static func hasGapsOrOverlaps(_ ranges: [CMTimeRange]) -> Bool {
        zip(ranges, ranges.dropFirst()).contains { $0.end != $1.start }
    }

    /// Builds a composition that plays the given ranges back to back, with every track of the
    /// source: subtitles too, and alternate audio stays disabled.
    ///
    /// Timecode is left out when the ranges have gaps or overlap. It's usually one sample for the
    /// whole video, so the export would just count on there and show wrong times after it.
    ///
    /// Ranges on both sides of a cut are read from two copies of the asset. If both need the same frames,
    /// the export would otherwise write them only once, and show nothing after the cut until the next ones.
    /// `copy` should have been made along with the asset; see `secondCopy`.
    static func makeComposition(asset: AVAsset, copy: AVURLAsset? = nil, ranges: [CMTimeRange],
                                placement: CutPlacement = .frameEnd) async throws -> AVMutableComposition {
        let composition = AVMutableComposition()
        let hasCuts = hasGapsOrOverlaps(ranges)
        let tracks = try await asset.load(.tracks).filter { !hasCuts || $0.mediaType != .timecode }

        // Without a cut, the same frames can go on.
        let copy = hasCuts ? copy ?? secondCopy(of: asset) : nil
        if let copy { try await loadTracks(of: copy) }
        // Tracks don't keep their asset alive.
        defer { withExtendedLifetime(copy) {} }

        // The exported file rounds the cuts of a track to its time scale. The default, often 600, doesn't fit
        // the frames of a video with 144 fps, for example. With many cuts, the rounding adds up, and subtitles
        // would drift away from the video. So they use the same scale, up to a limit.
        let mainVideo = try await MediaSummary.shownVideoTracks(in: tracks).first
        let videoScale = try await mainVideo?.load(.naturalTimeScale)
        let timescale = FrameStepper.timescale(for: videoScale ?? 0)
        // Files store how long a text is shown in 32 bits. With a finer scale, the export of a long one fails.
        let longestText = try await max(1, asset.load(.duration).seconds.rounded(.up))
        let longestScale = CMTimeScale(max(1, Double(Int32.max) / longestText))
        let textScale = min(timescale, 90_000, longestScale)

        var pairs: [(source: AVAssetTrack, copy: AVAssetTrack, target: AVMutableCompositionTrack,
                     range: CMTimeRange)] = []
        for track in tracks {
            let (transform, volume, trackRange, isEnabled) = try await track.load(
                .preferredTransform, .preferredVolume, .timeRange, .isEnabled)
            let (language, languageTag) = try await track.load(.languageCode, .extendedLanguageTag)
            guard let target = composition.addMutableTrack(withMediaType: track.mediaType,
                                                           preferredTrackID: kCMPersistentTrackID_Invalid)
            else { throw ExportError.failed }
            switch track.mediaType {
            case .video where track.trackID == mainVideo?.trackID: target.naturalTimeScale = timescale
            // Others can show a picture for as long as a text, such as those of chapters. Their own scale fits.
            case .video:
                target.naturalTimeScale = try await min(timescale, max(longestScale, track.load(.naturalTimeScale)))
            // Sound has a fine one of its own, and timecode counts frames in its own.
            case .audio, .timecode: break
            default: target.naturalTimeScale = textScale
            }
            target.preferredTransform = transform
            target.preferredVolume = volume
            target.isEnabled = isEnabled
            if let language { target.languageCode = language }
            if let languageTag { target.extendedLanguageTag = languageTag }
            var trackCopy = track
            if let copy {
                guard let found = try await copy.loadTrack(withTrackID: track.trackID) else { throw ExportError.failed }
                trackCopy = found
            }
            var shownRange = trackRange
            if track.mediaType == .video, try await TransportStream.isStream(track) {
                let source = try await FrameStepper.Source(track, duration: asset.load(.duration))
                shownRange = try await TransportStream.shownRange(of: source)
            }
            pairs.append((track, trackCopy, target, shownRange))
        }
        // Associations tie a timecode or subtitle track to the track it belongs to.
        for pair in pairs {
            for type in try await pair.source.load(.availableTrackAssociationTypes) {
                for associated in try await pair.source.loadAssociatedTracks(ofType: type) {
                    if let other = pairs.first(where: { $0.source.trackID == associated.trackID }) {
                        pair.target.addTrackAssociation(to: other.target, type: type)
                    }
                }
            }
        }

        for pair in pairs {
            var pieces = pieces(of: ranges, within: pair.range)
            if hasCuts, pair.source.mediaType == .video {
                let source = try await FrameStepper.Source(pair.source, duration: asset.load(.duration))
                pieces = try await BlockingIO.run { [pieces] _ in
                    movingCutsWithinFrames(pieces, placement: placement, frameAt: source.frames().frameRange(at:))
                }
            }
            var usesCopy = false
            for (i, piece) in pieces.enumerated() {
                if i > 0, pieces[i - 1].source.end != piece.source.start { usesCopy.toggle() }
                try pair.target.insertTimeRange(piece.source, of: usesCopy ? pair.copy : pair.source, at: piece.start)
            }
        }
        return composition
    }

    /// What to do about cuts within a single frame, as in the still parts of screen recordings. All look
    /// the same, but the export may also write a later frame that the still one builds on. It can end up
    /// where the next piece shows a still frame. None of these always avoids that; see
    /// `exportFirstUsable`.
    enum CutPlacement {
        /// The order to try them in.
        static let all: [CutPlacement] = [.frameEnd, .joined, .unchanged]

        /// Joins the pieces, and moves those that lie within a frame up to its end.
        case frameEnd
        /// Only joins the pieces.
        case joined
        case unchanged
    }

    /// A part of a track, and where it starts in the composition.
    struct Piece: Equatable {
        var source: CMTimeRange
        var start: CMTime
        var end: CMTime { start + source.duration }
    }

    /// What a track that lasts for `trackRange` has in the ranges.
    private static func pieces(of ranges: [CMTimeRange], within trackRange: CMTimeRange) -> [Piece] {
        var pieces: [Piece] = []
        var cursor = CMTime.zero
        for range in ranges {
            let overlap = range.intersection(trackRange)
            if overlap.duration > .zero {
                pieces.append(Piece(source: overlap, start: cursor + (overlap.start - range.start)))
            }
            cursor = cursor + range.duration
        }
        return pieces
    }

    /// Moves cuts that leave out a part of a single frame to the end of that frame, which looks the same:
    /// the frame just goes on for as long as both sides show it.
    static func movingCutsWithinFrames(_ pieces: [Piece], placement: CutPlacement,
                                       frameAt: (CMTime) -> CMTimeRange) -> [Piece] {
        guard placement != .unchanged else { return pieces }
        var moved: [Piece] = []
        for piece in pieces {
            guard let last = moved.last, last.end == piece.start, last.source.end < piece.source.start,
                  case let frame = frameAt(piece.source.start),
                  frame.start <= last.source.end, piece.source.start < frame.end else {
                moved.append(piece)
                continue
            }
            let shown = min(piece.source.end, frame.end) - piece.source.start
            moved[moved.count - 1].source.duration = last.source.duration + shown
            if piece.source.end > frame.end {
                moved.append(Piece(source: CMTimeRange(start: frame.end, end: piece.source.end),
                                   start: piece.start + shown))
            }
        }
        guard placement == .frameEnd else { return moved }
        return moved.map { piece in
            let frame = frameAt(piece.source.start)
            guard frame.start <= piece.source.start, piece.source.end < frame.end else { return piece }
            return Piece(source: CMTimeRange(start: frame.end - piece.source.duration, end: frame.end),
                         start: piece.start)
        }
    }

    /// The same file, but another one to an export, which tells files apart by their URL.
    ///
    /// An asset goes on with the file it was loaded from, even if that is renamed or replaced. So make
    /// and load the copy right along with it: later, there could be another video at the URL.
    static func secondCopy(of asset: AVAsset) -> AVURLAsset? {
        (asset as? AVURLAsset).flatMap { anotherAsset(for: $0.url, number: 2) }
    }

    /// Assets with different numbers are different files to an export.
    static func anotherAsset(for url: URL, number: Int) -> AVURLAsset? {
        guard var components = URLComponents(url: url, resolvingAgainstBaseURL: true) else { return nil }
        components.fragment = String(number)
        return components.url.map { AVURLAsset(url: $0, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true]) }
    }

    private static func loadTracks(of copy: AVURLAsset) async throws {
        do {
            _ = try await copy.load(.tracks)
        } catch {
            // The original doesn't notice that it's gone.
            try await checkCanRead(copy.url)
            throw error
        }
    }

    /// The source of a composition track, and the parts of it that are shown. Nil if there are none, only
    /// a gap: such tracks won't be in the file.
    private static func shownParts(of track: AVCompositionTrack, from source: AVAsset)
        async throws -> (original: AVAssetTrack, parts: [CMTimeRange])? {
        let used = track.segments.filter { !$0.isEmpty }
        guard let id = used.first?.sourceTrackID,
              let original = try await source.loadTrack(withTrackID: id) else { return nil }
        // The source may have gaps of its own.
        let filled = try await original.load(.segments).filter { !$0.isEmpty }.map(\.timeMapping.target)
        let parts = used.flatMap { segment in filled.map { $0.intersection(segment.timeMapping.source) } }
            .filter { $0.duration > .zero }
        return parts.isEmpty ? nil : (original, parts)
    }

    private typealias VideoTrackPair = (exported: AVAssetTrack, composed: AVCompositionTrack,
                                        original: AVAssetTrack, parts: [CMTimeRange])

    /// The video tracks of an exported composition of `source` that somebody sees, with those they were made from.
    /// See `MediaSummary.shownVideoTracks`; images of chapters don't count either. Throws if one is missing. Empty
    /// if it isn't clear which belong together.
    private static func visibleVideoTracks(of output: AVAsset, composition: AVComposition,
                                           source: AVAsset) async throws -> [VideoTrackPair] {
        let sourceChapters = try await chapterTrackIDs(of: source)
        let composed = composition.tracks(withMediaType: .video)
        // Also those with only a gap: they are shown, too.
        let withoutChapters = composed.filter { track in
            !track.segments.contains { !$0.isEmpty && sourceChapters.contains($0.sourceTrackID) }
        }
        let visible = Set(try await MediaSummary.shownVideoTracks(in: withoutChapters).map(\.trackID))

        var used: [(composed: AVCompositionTrack, original: AVAssetTrack, parts: [CMTimeRange])] = []
        for track in composed {
            guard let (original, parts) = try await shownParts(of: track, from: source) else { continue }
            used.append((track, original, parts))
        }
        var exported = try await output.loadTracks(withMediaType: .video)
        if exported.count != used.count {
            // The export may leave out disabled tracks and chapter images. Then only the others are compared.
            used = used.filter { visible.contains($0.composed.trackID) }
            let chapters = try await chapterTrackIDs(of: output)
            exported = exported.filter { !chapters.contains($0.trackID) }
            if withoutChapters.contains(where: \.isEnabled) {
                // If only disabled ones are left, the others are missing.
                var shown: [AVAssetTrack] = []
                for track in exported where try await track.load(.isEnabled) { shown.append(track) }
                exported = shown
            } else {
                exported = Array(exported.prefix(1))
            }
        }
        if exported.count < used.count {
            // It may also leave out one that is hardly shown.
            used = used.filter { $0.parts.map(\.duration.seconds).reduce(0, +) > longestIgnoredGap }
            if exported.count < used.count {
                for track in used where try await TransportStream.isStream(track.original) { return [] }
                throw UnexpectedGap()
            }
        }
        guard exported.count == used.count else { return [] }
        return zip(exported, used).map { ($0, $1.composed, $1.original, $1.parts) }
            .filter { visible.contains($0.composed.trackID) }
    }

    /// Throws if video is missing from an exported composition of `source`, or ends too early. The system doesn't
    /// report these. Transport streams aren't checked: after damage, what is left of them is saved, with a message.
    static func checkForMissingVideo(in output: AVAsset, composition: AVComposition, source: AVAsset) async throws {
        for track in try await visibleVideoTracks(of: output, composition: composition, source: source) {
            let segments = try await track.exported.load(.segments)
            let end = segments.last { !$0.isEmpty }?.timeMapping.target.end ?? .zero
            // The file also has those of the source.
            let count = max(track.composed.segments.count, track.parts.count, segments.count)
            let rounding = Double(count) * longestRounding
            guard end.seconds < shownEnd(of: track).seconds - longestIgnoredGap - rounding else { continue }
            if try await !TransportStream.isStream(track.original) { throw UnexpectedGap() }
        }
    }

    /// Throws if an exported composition of `source` shows other pictures than it should.
    private static func checkPictures(in output: AVAsset, composition: AVComposition, source: AVAsset,
                                      changesSpeed: Bool, acceptsEarlyFrames: Bool) async throws {
        // First, as the other check may take wrong frames for lost ones. Another attempt may avoid wrong ones.
        if changesSpeed {
            try await checkFrames(in: output, composition: composition, source: source,
                                  acceptsEarlyFrames: acceptsEarlyFrames)
        }
        try await checkForLostReferences(in: output, composition: composition, source: source)
    }

    /// Throws if an exported composition of `source` lacks frames that others need. Only AV1 videos are checked, as no
    /// others are known to be wrong about which frames are needed.
    static func checkForLostReferences(in output: AVAsset, composition: AVComposition, source: AVAsset) async throws {
        // The keyframes of the others may be elsewhere.
        for track in try await visibleVideoTracks(of: output, composition: composition, source: source) {
            let formats = try await track.original.load(.formatDescriptions)
            guard formats.contains(where: { $0.mediaSubType.rawValue == kCMVideoCodecType_AV1 }) else { continue }
            let (exported, original, parts) = try await framesToCompare(of: track, in: output, source: source)
            let areMissing = try await BlockingIO.run { isCancelled in
                LostReferences.areMissing(in: exported.frames(), parts: parts, of: original.frames(),
                                          isCancelled: isCancelled)
            }
            if areMissing { throw ExportError.startsBetweenKeyframes }
        }
    }

    /// Where the last picture of a composed track ends. Other tracks may go on after it.
    private static func shownEnd(of track: VideoTrackPair) -> CMTime {
        for segment in track.composed.segments.reversed() where !segment.isEmpty {
            let (source, target) = (segment.timeMapping.source, segment.timeMapping.target)
            let shown = track.parts.map { $0.intersection(source) }.filter { $0.duration > .zero }
            if let end = shown.map(\.end).max() { return target.start + (end - source.start) }
        }
        return .zero
    }

    /// By how much rounding may shorten each segment of an exported file, in seconds.
    private static let longestRounding = 0.002

    /// Throws if the video in an exported composition of `source` has gaps that it shouldn't have. The
    /// system doesn't report these.
    static func checkForGaps(in output: AVAsset, composition: AVComposition, source: AVAsset) async throws {
        for track in try await visibleVideoTracks(of: output, composition: composition, source: source) {
            // What comes after the last picture is no gap, and mustn't hide one.
            let end = shownEnd(of: track)
            let expected = end.seconds - track.parts.map(\.duration.seconds).reduce(0, +)
            // Not how long the track is: rounding may shorten each range a little.
            let gaps = try await track.exported.load(.segments).filter(\.isEmpty).map(\.timeMapping.target)
                .filter { $0.start.seconds < end.seconds - longestIgnoredGap }
                .map(\.duration.seconds).reduce(0, +)
            if gaps > expected + longestIgnoredGap { throw UnexpectedGap() }
        }
    }

    /// In seconds.
    static let longestIgnoredGap = 0.1

    /// Whether some of the video plays faster or slower than it was recorded, or stands still. The system
    /// often exports the wrong frames of such videos, without an error. False as well if this can't be found
    /// out, as for a transport stream that was cut off: its export may still be fine. With `ranges`, only
    /// looks there.
    private static func hasChangedSpeed(_ asset: AVAsset, in ranges: [CMTimeRange]? = nil) async -> Bool {
        for track in (try? await asset.loadTracks(withMediaType: .video)) ?? [] {
            guard let segments = try? await track.load(.segments) else { continue }
            let changed = parts(of: segments, where: isSpeedChange)
            if ranges.map({ overlap(changed, $0) }) ?? !changed.isEmpty { return true }
        }
        return false
    }

    /// Where sound was slowed down in a way that lets it play too early in an export, by up to about 0.3 s. The
    /// system gets that wrong for compressed sound, and for any sound that slows down in many short steps.
    static func soundThatMayPlayEarly(in asset: AVAsset) async -> [CMTimeRange] {
        var early: [CMTimeRange] = []
        for track in (try? await asset.loadTracks(withMediaType: .audio)) ?? [] {
            guard let (segments, formats, isEnabled) = try? await track.load(.segments, .formatDescriptions, .isEnabled),
                  isEnabled else { continue }
            let isCompressed = formats.contains { $0.mediaSubType != .linearPCM }
            early += parts(of: segments) { added, recorded in
                added > 0 && isSpeedChange(added, recorded) && (isCompressed || recorded + added < 0.1)
            }
        }
        return early
    }

    /// The two lengths of a segment can be rounded to different time scales. A short step of a gradual change
    /// adds little too, so it's told from a rounding error by its speed.
    private static func isSpeedChange(_ added: Double, _ recorded: Double) -> Bool {
        abs(added) > min(0.01, max(0.0002, recorded * 0.05))
    }

    /// Where the segments are shown whose speed was changed as asked for, by the seconds that this added to
    /// those recorded.
    private static func parts(of segments: [AVAssetTrackSegment],
                              where isChanged: (_ added: Double, _ recorded: Double) -> Bool) -> [CMTimeRange] {
        segments.filter {
            let (recorded, shown) = ($0.timeMapping.source.duration, $0.timeMapping.target.duration)
            return !$0.isEmpty && isChanged((shown - recorded).seconds, recorded.seconds)
        }.map(\.timeMapping.target)
    }

    static func overlap(_ parts: [CMTimeRange], _ ranges: [CMTimeRange]) -> Bool {
        parts.contains { part in ranges.contains { $0.intersection(part).duration > .zero } }
    }

    /// Throws if an exported composition of `source` shows other frames than it should. Early frames only count
    /// if `acceptsEarlyFrames` is false, or if the changed speed may be what makes them wrong.
    static func checkFrames(in output: AVAsset, composition: AVComposition, source: AVAsset,
                            acceptsEarlyFrames: Bool) async throws {
        for track in try await visibleVideoTracks(of: output, composition: composition, source: source) {
            let (exported, original, shown) = try await framesToCompare(of: track, in: output, source: source)
            let end = exported.segments.last { !$0.isEmpty }?.timeMapping.target.end ?? .zero
            let expectedEnd = shown.last?.target.end ?? .zero
            guard end.seconds <= expectedEnd.seconds + longestIgnoredGap else { throw WrongFrames() }
            let changed = parts(of: original.segments, where: isSpeedChange)
            let isRight = try await BlockingIO.run { isCancelled in
                let early = !acceptsEarlyFrames ? []
                    : earlyFrames(in: exported.frames(), segments: shown, of: original.frames(),
                                  isCancelled: isCancelled)
                        .filter { !overlap(changed, $0.segments) }
                return showsSameFrames(exported.frames(), shown: shown, of: original.frames(),
                                       early: early, isCancelled: isCancelled)
            }
            guard isRight else { throw WrongFrames() }
        }
    }

    /// Only the middle of shorter frames is compared.
    private static let shortestComparedAtEnds = CMTime(value: 40, timescale: 1000)

    /// Tells frames apart by the size of their data, which the export doesn't change. If the one before or after is
    /// as large, as in uncompressed videos, also by the data itself if it can tell, which takes longer to read. Their times alone
    /// wouldn't do: at a constant frame rate, those of a wrong frame can be the same. `shown` maps the parts of
    /// the source that should be shown to their place in the exported track.
    private static func showsSameFrames(_ exported: FrameStepper, shown: [CMTimeMapping], of source: FrameStepper,
                                        early: [EarlyFrame], isCancelled: () -> Bool) -> Bool {
        // Shorter differences come from rounding.
        let longestIgnored = CMTime(value: 20, timescale: 1000)
        let longestGap = CMTime(seconds: longestIgnoredGap, preferredTimescale: 1000)
        for part in shown {
            let offset = part.target.start - part.source.start
            var time = part.source.start
            var wrong = CMTime.zero
            var previousSize: Int64?
            // By how much early frames cut short the last ones. Nothing warns of those that are too short.
            var lost = CMTime.zero
            while time < part.source.end, !isCancelled() {
                let next = min(source.time(from: time, by: 1), part.source.end)
                guard next > time else { break }
                // An early frame only cuts this one short.
                let place = CMTimeRange(start: time + offset, end: next + offset)
                var earlyFrame = early.first { $0.cutShort.start == time && place.containsTime($0.time) }
                // After the middle of a short one, it makes no difference.
                if let start = earlyFrame?.time, next - time <= shortestComparedAtEnds,
                   start - place.start > place.end - start { earlyFrame = nil }
                let end = earlyFrame.map { $0.time - offset } ?? next
                // Halfway, and near both ends of longer frames, as another one may be shown for only a part of the
                // time. Not right at the ends, as rounding can move them.
                let middle = time + CMTimeMultiplyByRatio(end - time, multiplier: 1, divisor: 2)
                // The second one of each pair counts if there's no picture at the first: small gaps are fine.
                var places = [(middle, middle)]
                if end - time > shortestComparedAtEnds {
                    places += [(time + longestIgnored, min(time + longestGap, middle)),
                               (end - longestIgnored, max(end - longestGap, middle))]
                }
                func size(at time: CMTime) -> Int64? { exported.dataSize(ofFrameAt: time + offset) }
                lost = earlyFrame != nil && next - time <= longestGap ? lost + (next - end) : .zero
                if lost > longestGap { return false }
                // The source shows the same frame at all of them. It may have gaps of its own.
                let expected = source.dataSize(ofFrameAt: middle)
                func isWrong(_ expected: Int64) -> Bool {
                    if places.contains(where: { (size(at: $0) ?? size(at: $1)) != expected }) { return true }
                    // The one before the first isn't known.
                    guard time == part.source.start || previousSize == expected
                            || source.dataSize(ofFrameAt: next) == expected,
                          source.dataOnlyDependsOnPicture(at: middle) else { return false }
                    let shown = places.map { (size(at: $0) == nil ? $1 : $0) + offset }
                    return hasOtherData(exported, at: shown, than: source, at: middle)
                }
                if end > time, let expected, isWrong(expected) {
                    wrong = wrong + (end - time)
                    if wrong > longestIgnored { return false }
                } else {
                    wrong = .zero
                }
                previousSize = expected
                time = next
            }
        }
        return true
    }

    /// Whether the export shows another frame at any of these times. Those that can't be read don't count.
    private static func hasOtherData(_ exported: FrameStepper, at exportedTimes: [CMTime],
                                     than source: FrameStepper, at time: CMTime) -> Bool {
        autoreleasepool {
            guard let original = source.data(ofFrameAt: time) else { return false }
            return exportedTimes.contains { time in exported.data(ofFrameAt: time).map { $0 != original } ?? false }
        }
    }

    /// The error to show for one from an export of these ranges of `asset`.
    private static func explained(_ error: Error, in asset: AVAsset, source: FollowedItem?, ranges: [CMTimeRange],
                                  fileType: AVFileType) async -> Error {
        if case ExportError.incompleteVideo = error {
            return await whatIsIncomplete(in: asset, source: source, ranges: ranges, fileType: fileType)
        }
        let isUnclear = switch error {
        case is WrongFrames, ExportError.failed: true
        // The system can't name this one either.
        case let error as AVError: (error.userInfo[NSUnderlyingErrorKey] as? NSError)?.code == -16364
        default: false
        }
        guard isUnclear, !Task.isCancelled else { return error }
        // Frames are only compared if the speed changes somewhere. In these ranges, it may change too little to tell.
        if error is WrongFrames { return ExportError.changedSpeed }
        return await hasChangedSpeed(asset, in: ranges) ? ExportError.changedSpeed : error
    }

    /// Where the video in an exported composition of `source` first shows a later frame while the source
    /// still shows the one before; see `CutPlacement`. Nil if it doesn't.
    static func earlyFrame(in output: AVAsset, composition: AVComposition,
                           source: AVAsset) async throws -> CMTime? {
        var times: [CMTime] = []
        for track in try await visibleVideoTracks(of: output, composition: composition, source: source) {
            let (exported, original, segments) = try await framesToCompare(of: track, in: output, source: source)
            let early = try await BlockingIO.run { isCancelled in
                earlyFrames(in: exported.frames(), segments: segments, of: original.frames(),
                            isCancelled: isCancelled)
            }
            if let first = early.first(where: { $0.cutShort.duration.seconds > longestIgnoredGap }) { times.append(first.time) }
        }
        return times.min()
    }

    /// What is needed to compare the frames of an exported track with those it was made from; see `partsAsExported`.
    private static func framesToCompare(of track: VideoTrackPair, in output: AVAsset, source: AVAsset) async throws
        -> (exported: FrameStepper.Source, original: FrameStepper.Source, parts: [CMTimeMapping]) {
        let exported = try await FrameStepper.Source(track.exported, duration: output.load(.duration))
        let original = try await FrameStepper.Source(track.original, duration: source.load(.duration))
        return (exported, original, partsAsExported(of: track.composed, in: exported.segments))
    }

    /// What a composed track shows, at the times where it is in the exported one.
    static func partsAsExported(of composed: AVCompositionTrack,
                                in exported: [AVAssetTrackSegment]) -> [CMTimeMapping] {
        let edits = composed.segments.enumerated().filter { !$0.element.isEmpty }
        var parts = edits.map(\.element.timeMapping)
        // Rounding may shorten each range and each gap a little, which adds up.
        let starts = exported.filter { !$0.isEmpty }.map(\.timeMapping.target.start)
        var shift = CMTime.zero
        for (i, edit) in edits.enumerated() {
            let start = parts[i].target.start
            // The export may have split or joined some of them.
            let isSame = starts.count == parts.count
            let found = isSame ? starts[i] : starts.min {
                CMTimeAbsoluteValue($0 - start) < CMTimeAbsoluteValue($1 - start)
            }
            // A larger difference would be a mistake of the export.
            if let found, abs((found - start).seconds) <= Double(edit.offset) * longestRounding {
                shift = found - start
            } else if isSame {
                shift = .zero
            }
            parts[i].target.start = start + shift
        }
        return parts
    }

    private struct EarlyFrame {
        /// In the exported track.
        var time: CMTime
        /// The frame that should still be shown, in the time of the source.
        var cutShort: CMTimeRange
        /// What the segment with that frame shows of the source, and the earlier ones that the early frame may
        /// have been written for.
        var segments: [CMTimeRange]
    }

    private static func earlyFrames(in exported: FrameStepper, segments: [CMTimeMapping], of source: FrameStepper,
                                    isCancelled: () -> Bool) -> [EarlyFrame] {
        var found: [EarlyFrame] = []
        // How much the start of a frame may differ due to rounding. A wrong one can start just 10 ms later.
        let tolerance = CMTime(value: 3, timescale: 1000)
        // Until when a frame written for an earlier segment may appear. It keeps its distance from the end
        // of that one. The export only writes the next few frames, as others don't build on later ones.
        var limit = CMTime.zero
        var earlier: [(source: CMTimeRange, limit: CMTime)] = []
        for segment in segments {
            let offset = segment.target.start - segment.source.start
            var time = segment.source.start
            earlier.removeAll { $0.limit <= segment.target.start }
            while time + offset < limit, !isCancelled() {
                let next = min(source.time(from: time, by: 1), segment.source.end)
                guard next > time else { break }
                // How far from the start and end of the frame to look. Shorter mistakes are hard to notice.
                let margin = next - time > shortestComparedAtEnds ? CMTime(value: 20, timescale: 1000)
                    : CMTimeMultiplyByRatio(next - time, multiplier: 1, divisor: 4)
                func isEarly(at time: CMTime) -> Bool {
                    guard let age = source.age(ofFrameAt: time),
                          let exportedAge = exported.age(ofFrameAt: time + offset) else { return false }
                    return exportedAge < age - tolerance
                }
                // Another frame may have come at any time until then, or even before the segment.
                if isEarly(at: next - margin) {
                    let start = isEarly(at: time + margin) ? time + offset
                        : exported.time(from: time + offset + margin, by: 1)
                    found.append(EarlyFrame(time: start, cutShort: CMTimeRange(start: time, end: next),
                                            segments: earlier.map(\.source) + [segment.source]))
                }
                time = next
            }
            let ownLimit = source.time(from: segment.source.end, by: 8) + offset
            earlier.append((segment.source, ownLimit))
            limit = max(limit, ownLimit)
        }
        return found
    }

    struct MergedExport {
        var url: URL
        /// Where a later frame may appear too early, if that couldn't be avoided.
        var earlyFrame: CMTime?
    }

    /// Exports the given ranges back to back as one file; see `export`.
    @discardableResult
    static func exportMerged(asset: AVAsset,
                             copy: AVURLAsset? = nil,
                             source: FollowedItem? = nil,
                             ranges: [CMTimeRange],
                             to folder: FollowedItem,
                             name: String,
                             suffix: String = "",
                             fileType: AVFileType,
                             placements: [CutPlacement] = CutPlacement.all,
                             checkFolder: @escaping @Sendable (URL) throws -> Void = { _ in },
                             makeWorkFolder: @escaping @Sendable (URL) throws -> URL = { try WorkFolders().make(for: $0) },
                             progress: @escaping @Sendable (Double) -> Void) async throws -> MergedExport {
        let hasCuts = hasGapsOrOverlaps(ranges)
        // Without those that change nothing.
        var attempts: [(composition: AVMutableComposition, placement: CutPlacement)] = []
        for placement in hasCuts ? placements : [.unchanged] {
            let composition = try await makeComposition(asset: asset, copy: copy, ranges: ranges, placement: placement)
            if !attempts.contains(where: { videoRanges(of: $0.composition) == videoRanges(of: composition) }) {
                attempts.append((composition, placement))
            }
        }
        // If there may be another attempt, each only fills half of what is left, so that the progress never
        // goes back.
        var progressStart = 0.0
        /// See `TransportStream`. Nil if the assets that are open already will do, or have to.
        func compositionOfOwnAssets(_ placement: CutPlacement) async throws -> AVMutableComposition? {
            let url = try await source?.currentURL
            async let first = TransportStream.ownAsset(for: asset, reading: ranges, at: url)
            async let second = TransportStream.ownAsset(for: asset, reading: ranges, at: url, number: 4)
            guard let own = try await first, let ownCopy = try await second else { return nil }
            let composition = try? await makeComposition(asset: own, copy: ownCopy, ranges: ranges,
                                                         placement: placement)
            try Task.checkCancellation()
            return composition
        }
        // A composition has none of its own. The video matters more.
        let metadata = try? await metadata(of: asset, for: ranges, in: fileType)
        func exportOnce(_ attempt: (composition: AVMutableComposition, placement: CutPlacement),
                        acceptsEarlyFrame: Bool) async throws -> MergedExport {
            // Each attempt reads it again.
            let composition = try await compositionOfOwnAssets(attempt.placement) ?? attempt.composition
            let start = progressStart
            let share = attempts.count == 1 ? 1 : (1 - start) / 2
            progressStart += share
            // The video matters more than these, so it's exported even if they can't be read.
            let details = (try? await trackDetails(of: asset, in: composition, for: fileType)) ?? [:]
            var early: CMTime?
            let saved = try await export(asset: composition, source: source, timeRange: nil,
                                         metadata: metadata, to: folder, name: name, suffix: suffix,
                                         fileType: fileType, checkFolder: checkFolder,
                                         makeWorkFolder: makeWorkFolder,
                                         progress: { progress(start + share * $0) }) { file in
                let output = AVURLAsset(url: file)
                try await checkForMissingVideo(in: output, composition: composition, source: asset)
                try await checkForGaps(in: output, composition: composition, source: asset)
                try await checkPictures(in: output, composition: composition, source: asset,
                                        changesSpeed: hasChangedSpeed(asset), acceptsEarlyFrames: hasCuts)
                if hasCuts {
                    // The file is fine otherwise, so it's kept if this can't be found out.
                    early = try? await earlyFrame(in: output, composition: composition, source: asset)
                    try Task.checkCancellation()
                }
                if early != nil, !acceptsEarlyFrame { throw FrameTooEarly() }
                try await add(details, to: file, fileType: fileType)
            }
            return MergedExport(url: saved, earlyFrame: early)
        }
        let merged: MergedExport
        do {
            merged = try await exportFirstUsable(attempts, export: exportOnce)
        } catch {
            throw await explained(error, in: asset, source: source, ranges: ranges, fileType: fileType)
        }
        // The caller may have given up, and another export may be showing its progress.
        if !Task.isCancelled { progress(1) }
        return merged
    }

    /// Exports the first attempt that has no gap, no wrong frames, and no early frame. If there's none, a frame that comes
    /// too early is better than no video. If the first attempt fails in another way, the others would too, but
    /// a later one may fail only due to how it joins the segments.
    static func exportFirstUsable<Attempt>(
        _ attempts: [Attempt], export: (Attempt, _ acceptsEarlyFrame: Bool) async throws -> MergedExport)
        async throws -> MergedExport {
        var withEarlyFrame: Attempt?
        var otherError: Error?
        for (i, attempt) in attempts.enumerated() {
            do {
                return try await export(attempt, i == attempts.count - 1)
            } catch is FrameTooEarly {
                withEarlyFrame = withEarlyFrame ?? attempt
            } catch where error is UnexpectedGap || error is WrongFrames {
            } catch where i > 0 && !Task.isCancelled && mayOnlyAffectOneRange(error) {
                otherError = error
            }
        }
        guard let withEarlyFrame else { throw otherError ?? ExportError.failed }
        do {
            // Its file wasn't kept, as the next attempt could have been better.
            return try await export(withEarlyFrame, true)
        } catch where error is UnexpectedGap || error is WrongFrames {
            throw ExportError.failed
        }
    }

    struct FrameTooEarly: Error {}
    /// Video is missing: between two parts, at the end, or all of it.
    struct UnexpectedGap: Error {}
    struct WrongFrames: Error {}

    private static func videoRanges(of composition: AVComposition) -> [[CMTimeRange]] {
        composition.tracks(withMediaType: .video).map { track in
            track.segments.flatMap { [$0.timeMapping.source, $0.timeMapping.target] }
        }
    }

    /// The error for an export of these ranges that failed as something is missing from the file.
    private static func whatIsIncomplete(in asset: AVAsset, source: FollowedItem?, ranges: [CMTimeRange],
                                         fileType: AVFileType) async -> ExportError {
        let includesTimecode = timecodeLoss(merging: ranges, fileType: fileType) == nil
        guard keepsChapters(in: fileType),
              let missing = try? await KeyframeScanner.missingTimecodeOrChapters(
                asset, source: source?.currentURL, in: ranges, includesTimecode: includesTimecode),
              !missing.isEmpty
        else { return .incompleteVideo }
        if await fitsMP4(asset) { return .incompleteTimecodeOrChapters }
        // Nothing leaves out chapters then.
        return missing == [.timecode] ? .incompleteTimecode : .incompleteVideo
    }

    /// Whether the video can be exported to MP4, which leaves out timecode and chapters.
    static func fitsMP4(_ asset: AVAsset) async -> Bool { await fits(asset, .mp4) }

    private static func fits(_ asset: AVAsset, _ fileType: AVFileType) async -> Bool {
        await AVAssetExportSession.compatibility(ofExportPreset: AVAssetExportPresetPassthrough,
                                                 with: asset, outputFileType: fileType)
    }

    /// The metadata of a video for an export of these ranges, one after another, to a file of this type.
    private static func metadata(of asset: AVAsset, for ranges: [CMTimeRange],
                                 in fileType: AVFileType) async throws -> [AVMetadataItem] {
        var metadata: [AVMetadataItem] = []
        var hasDate = false
        var releaseDate: String?
        var hasOtherReleaseDate = false
        var hasChapterList = false
        for item in try await asset.load(.metadata) {
            if chapterLists.contains(item.identifier) {
                guard !hasChapterList, let data = try? await item.load(.dataValue),
                      let list = ChapterList(data)?.shown(in: ranges), !list.chapters.isEmpty else { continue }
                let changed = AVMutableMetadataItem()
                // The system leaves it out if it has the identifier of the other kind of file.
                changed.identifier = fileType == .mov ? quickTimeChapterList : isoChapterList
                changed.dataType = kCMMetadataBaseDataType_RawData as String
                changed.value = list.data as NSData
                metadata.append(changed)
                hasChapterList = true
                continue
            }
            metadata.append(item)
            // Even if it's just a year: the system takes that for a time of today, which must not be added below.
            if item.commonKey == .commonKeyCreationDate { hasDate = true }
            // M4V files have the date here. It can also be just a year or in another form, which the system ignores.
            if item.identifier == .iTunesMetadataReleaseDate, let date = try? await item.load(.stringValue) {
                if date.prefixMatch(of: /\d{4}-\d{2}-\d{2}/) != nil {
                    releaseDate = date
                } else if date.count > 4 {
                    hasOtherReleaseDate = true
                }
            }
        }
        guard !hasDate else { return metadata }
        if let releaseDate {
            // In other files, the system takes the date of the export instead.
            if fileType != .m4v { metadata.append(textItem(.quickTimeMetadataCreationDate, releaseDate)) }
            return metadata
        }
        // In an M4V file, the header only has the date of the export, and a date would end up in the same place as the other.
        let isM4V = fileType == .m4v || (asset as? AVURLAsset)?.url.pathExtension.lowercased() == "m4v"
        if hasOtherReleaseDate, isM4V { return metadata }
        // The date may only be in the header of the file, which is new in an export.
        if let date = try? await asset.load(.creationDate) { metadata.append(date) }
        return metadata
    }

    private static func textItem(_ identifier: AVMetadataIdentifier?, _ value: String) -> AVMetadataItem {
        let item = AVMutableMetadataItem()
        item.identifier = identifier
        item.dataType = kCMMetadataBaseDataType_UTF8 as String
        item.value = value as NSString
        return item
    }

    private static let isoChapterList = AVMetadataIdentifier("uiso/chpl")
    private static let quickTimeChapterList = AVMetadataIdentifier("udta/chpl")
    private static let chapterLists: Set<AVMetadataIdentifier?> = [isoChapterList, quickTimeChapterList]

    /// What composition tracks can't hold: names, tags such as the one for commentary, and which
    /// tracks are alternatives, such as audio languages. Group 0 means no alternatives.
    private typealias TrackDetails = (group: Int, metadata: [AVMetadataItem], isChapters: Bool)

    /// The metadata to copy. Others, such as artwork, can make a track unreadable in another format.
    private static let copiedIdentifiers = nameIdentifiers.union([
        .quickTimeUserDataTaggedCharacteristic, .isoUserDataTaggedCharacteristic,
    ])
    private static let nameIdentifiers: Set<AVMetadataIdentifier> = [
        .quickTimeUserDataTrackName, .quickTimeUserDataFullName, .quickTimeMetadataTitle,
        .quickTimeMetadataDisplayName, isoTitle,
    ]
    private static let isoTitle = AVMetadataIdentifier("uiso/titl")
    private static let plainNameIdentifiers: Set = [AVMetadataIdentifier("udta/name"), AVMetadataIdentifier("uiso/name")]

    private static func hasName(_ metadata: [AVMetadataItem], among identifiers: Set<AVMetadataIdentifier>) -> Bool {
        !items(in: metadata, among: identifiers).isEmpty
    }

    private static func items(in metadata: [AVMetadataItem],
                              among identifiers: Set<AVMetadataIdentifier>) -> [AVMetadataItem] {
        metadata.filter { $0.identifier.map(identifiers.contains) ?? false }
    }

    /// The name in a `name` atom, which some tools write. It holds plain bytes and doesn't carry
    /// over to other formats, so this returns it as the kind of name that `fileType` uses.
    private static func plainName(in metadata: [AVMetadataItem],
                                  for fileType: AVFileType) async throws -> AVMetadataItem? {
        guard let atom = items(in: metadata, among: plainNameIdentifiers).first else { return nil }
        // AVFoundation gives the bytes from MP4, but from QuickTime a string read as Mac OS Roman,
        // even though tools write UTF-8.
        let text = try await atom.load(.stringValue)
        let bytes = try await atom.load(.dataValue) ?? text?.data(using: .macOSRoman)
        let decoded = bytes.flatMap { String(data: $0, encoding: .utf8) } ?? text
        guard let name = decoded?.trimmingCharacters(in: .controlCharacters), !name.isEmpty else { return nil }
        return textItem(fileType == .mov ? .quickTimeUserDataTrackName : isoTitle, name)
    }

    /// The details of the source tracks used in `composition`, in the order of its tracks.
    private static func trackDetails(of source: AVAsset,
                                     in composition: AVComposition,
                                     for fileType: AVFileType) async throws -> [AVMediaType: [TrackDetails]] {
        let groups = try await source.load(.trackGroups).map { $0.trackIDs.map(\.int32Value) }
        let chapterIDs = try await chapterTrackIDs(of: source)
        var detailsByType: [AVMediaType: [TrackDetails]] = [:]
        for track in composition.tracks {
            guard let (original, _) = try await shownParts(of: track, from: source) else { continue }
            let group = (groups.firstIndex { $0.contains(original.trackID) } ?? -1) + 1
            let all = try await original.load(.metadata)
            var metadata = items(in: all, among: copiedIdentifiers)
            if !hasName(metadata, among: nameIdentifiers), let name = try await plainName(in: all, for: fileType) {
                metadata.append(name)
            }
            detailsByType[track.mediaType, default: []].append(
                (group, metadata, chapterIDs.contains(original.trackID)))
        }
        return detailsByType
    }

    static func chapterTrackIDs(of asset: AVAsset) async throws -> Set<CMPersistentTrackID> {
        var ids: Set<CMPersistentTrackID> = []
        for track in try await asset.load(.tracks)
        where try await track.load(.availableTrackAssociationTypes).contains(.chapterList) {
            ids.formUnion(try await track.loadAssociatedTracks(ofType: .chapterList).map(\.trackID))
        }
        return ids
    }

    /// Pairs the tracks of an exported file with what is known about those they were made from. Nil if it
    /// isn't clear which belong together.
    private static func pairs<Track>(_ tracks: [Track], _ details: [TrackDetails]) -> [(Track, TrackDetails)]? {
        // Some formats leave out chapters, but keep subtitles of the same type.
        let details = tracks.count == details.count ? details : details.filter { !$0.isChapters }
        // The export numbers tracks anew but keeps their order.
        return tracks.count == details.count ? Array(zip(tracks, details)) : nil
    }

    /// Adds the details to an exported composition; see `changeHeader`.
    private static func add(_ detailsByType: [AVMediaType: [TrackDetails]],
                            to file: URL, fileType: AVFileType) async throws {
        guard detailsByType.values.joined().contains(where: { $0.group != 0 || !$0.metadata.isEmpty }) else { return }
        try await changeHeader(of: file, fileType: fileType) { movie in
            for (type, details) in detailsByType {
                // Types that the format can't hold were left out.
                guard let pairs = try await pairs(movie.loadTracks(withMediaType: type), details) else { continue }
                for (track, detail) in pairs {
                    track.alternateGroupID = detail.group
                    track.metadata = detail.metadata
                }
            }
        }
    }

    /// Adds the names in `name` atoms to an exported range of `source`, if the format didn't keep them. The
    /// system carries over everything else itself.
    private static func addPlainNames(of source: AVAsset, in range: CMTimeRange,
                                      to file: URL, fileType: AVFileType) async throws {
        var namesByType: [AVMediaType: [TrackDetails]] = [:]
        // The video matters more than these, so it's exported even if they can't be read.
        guard let chapterIDs = try? await chapterTrackIDs(of: source),
              let tracks = try? await source.load(.tracks) else { return }
        for track in tracks {
            guard let (segments, metadata) = try? await track.load(.segments, .metadata) else { return }
            // The others aren't in the file.
            guard segments.contains(where: {
                !$0.isEmpty && $0.timeMapping.target.intersection(range).duration > .zero
            }) else { continue }
            let name = hasName(metadata, among: nameIdentifiers) ? nil
                : try? await plainName(in: metadata, for: fileType)
            namesByType[track.mediaType, default: []].append(
                (group: 0, metadata: name.map { [$0] } ?? [], isChapters: chapterIDs.contains(track.trackID)))
        }
        namesByType = namesByType.filter { $0.value.contains { !$0.metadata.isEmpty } }

        var missing: [CMPersistentTrackID: AVMetadataItem] = [:]
        let output = AVURLAsset(url: file)
        for (type, names) in namesByType {
            guard let exported = try? await output.loadTracks(withMediaType: type),
                  let pairs = pairs(exported, names) else { continue }
            for (track, details) in pairs {
                guard let name = details.metadata.first, let metadata = try? await track.load(.metadata),
                      !hasName(metadata, among: nameIdentifiers.union(plainNameIdentifiers)) else { continue }
                missing[track.trackID] = name
            }
        }
        guard !missing.isEmpty else { return }
        try await changeHeader(of: file, fileType: fileType) { [missing] movie in
            for track in try await movie.load(.tracks) {
                if let name = missing[track.trackID] { track.metadata += [name] }
            }
        }
    }

    /// Only the movie header is written again. If that doesn't work, the file is put back as it was. Throws
    /// only if that fails too.
    private static func changeHeader(of file: URL, fileType: AVFileType,
                                     change: (AVMutableMovie) async throws -> Void) async throws {
        guard let backup = try? await BlockingIO.runToEnd({ try MovieHeaderBackup(of: file) }) else { return }
        do {
            let movie = AVMutableMovie(url: file)
            let trackCount = try await movie.load(.tracks).count
            try await change(movie)
            let handover = Handover(value: movie)
            try await BlockingIO.runToEnd {
                try handover.value.writeHeader(to: file, fileType: fileType, options: .addMovieHeaderToDestination)
            }
            // Writing can succeed and still leave tracks that can't be read.
            guard try await AVURLAsset(url: file).load(.tracks).count == trackCount else { throw ExportError.failed }
        } catch {
            try await BlockingIO.runToEnd { try backup.restore(to: file) }
        }
    }

    /// Exports to `folder` under this name, or a free one if it's taken by the time the export finishes.
    /// That one keeps `suffix`, the end of `name`, even if the name is too long. Returns where the file was
    /// saved. `metadata` replaces that of the asset; see `metadata(of:for:in:)`. `source` is the file of the
    /// video, if it may not be at the asset's URL anymore, as when its disk was renamed. `finish` can change
    /// the exported file before it's moved to `folder`. It's called again if the disk is renamed meanwhile, as
    /// it may not have found the file. `checkFolder` can refuse the place of `folder` before anything is written there.
    ///
    /// When cancelled or failed, this first cleans up, which may take forever if the volume doesn't respond.
    @discardableResult
    static func export(asset: AVAsset,
                       source: FollowedItem? = nil,
                       timeRange: CMTimeRange?,
                       metadata: [AVMetadataItem]? = nil,
                       to folder: FollowedItem,
                       name: String,
                       suffix: String = "",
                       fileType: AVFileType,
                       checkFolder: @escaping @Sendable (URL) throws -> Void = { _ in },
                       makeWorkFolder: @escaping @Sendable (URL) throws -> URL = { try WorkFolders().make(for: $0) },
                       progress: @escaping @Sendable (Double) -> Void,
                       finish: (URL) async throws -> Void = { _ in }) async throws -> URL {
        // Don't start a session for a task that's already cancelled.
        try Task.checkCancellation()
        let source = try await BlockingIO.runToEnd { source ?? sourceURL(of: asset).map(FollowedItem.init) }
        while true {
            let place = try await folder.currentURL
            do {
                return try await attempt()
            } catch {
                // A session goes on if the disk is renamed while it writes, but it can't start then.
                guard !Task.isCancelled, try await folder.currentURL != place else { throw error }
            }
        }

        func attempt() async throws -> URL {
            var assetToRead = asset
            if let timeRange {
                assetToRead = try await TransportStream.ownAsset(for: asset, reading: [timeRange],
                                                                 at: source?.currentURL) ?? asset
            }
            let (newSession, workFolder, workFolderID, work) = try await BlockingIO.runToEnd { [assetToRead] in
                guard let session = AVAssetExportSession(asset: assetToRead, presetName: AVAssetExportPresetPassthrough)
                else { throw ExportError.sessionUnavailable }
                guard session.supportedFileTypes.contains(fileType) else {
                    throw ExportError.unsupportedFileType(fileType)
                }
                let place = folder.url
                try checkFolder(place)
                let url = place.appendingPathComponent(name)
                try checkCanCreateFile(at: url)
                // Write to a private folder on the same volume and move the finished file into place.
                // A cancelled session can still create its file late, and `url` may have been taken by
                // another app in the meantime; neither may leave or delete anything at `url`.
                let workFolder = try makeWorkFolder(url)
                return (Handover(value: session), workFolder, WorkFolders().id(of: workFolder), FollowedItem(workFolder))
            }
            let session = newSession.value
            let changesSpeed = timeRange == nil ? false : await hasChangedSpeed(asset)
            // Leaves room for another attempt, so that the progress never goes back. At a changed speed, it's often needed.
            let share = timeRange == nil ? 1 : changesSpeed ? 0.5 : 0.9
            // It can be in the export folder, which may have been moved.
            @Sendable func removeWorkFolder(mayGetFile: Bool) {
                WorkFolders().remove(workFolder, at: work.movedURL, id: workFolderID, mayGetFile: mayGetFile)
            }
            do {
                session.outputURL = try await work.currentURL.appendingPathComponent(name)
                session.outputFileType = fileType
                session.shouldOptimizeForNetworkUse = false
                if let timeRange { session.timeRange = timeRange }
                if let metadata {
                    session.metadata = metadata
                } else if let timeRange, let metadata = try? await Self.metadata(of: asset, for: [timeRange], in: fileType) {
                    session.metadata = metadata
                }
                try await run(session, asset: asset, source: source, fileType: fileType,
                              progress: { progress(share * $0) })
                try await check(name, in: work, for: folder) { file in
                    if let timeRange {
                        let output = AVURLAsset(url: file)
                        let composition: AVComposition?
                        do {
                            composition = try await makeComposition(asset: asset, ranges: [timeRange])
                        } catch where !changesSpeed && !Task.isCancelled {
                            // Only needed to check the file, which is most likely fine.
                            composition = nil
                        }
                        if let composition {
                            try await checkForMissingVideo(in: output, composition: composition, source: asset)
                            try await checkPictures(in: output, composition: composition, source: asset,
                                                    changesSpeed: changesSpeed, acceptsEarlyFrames: false)
                        }
                        try await addPlainNames(of: asset, in: timeRange, to: file, fileType: fileType)
                    }
                    try await finish(file)
                }
                let saved = try await moveIntoPlace(name, from: work, to: folder, suffix: suffix)
                // Not waited for: cancelling meanwhile could make the saved file count as cancelled.
                DispatchQueue(label: "Exporter", qos: .utility).async { removeWorkFolder(mayGetFile: false) }
                // The caller may have given up, and another export may be showing its progress.
                if !Task.isCancelled { progress(1) }
                return saved
            } catch {
                let mayGetFile = session.status != .completed
                try? await BlockingIO.runToEnd { removeWorkFolder(mayGetFile: mayGetFile) }
                // Those of a merge are explained once no other way to join the segments is left.
                guard let timeRange else { throw error }
                if !(error is UnexpectedGap) {
                    let explanation = await explained(error, in: asset, source: source, ranges: [timeRange],
                                                      fileType: fileType)
                    guard case ExportError.changedSpeed = explanation else { throw explanation }
                }
                // The system often gets the same range right if it comes from a composition.
                return try await exportMerged(asset: asset, source: source, ranges: [timeRange], to: folder,
                                              name: name, suffix: suffix, fileType: fileType,
                                              checkFolder: checkFolder, makeWorkFolder: makeWorkFolder,
                                              progress: { progress(share + (1 - share) * $0) }).url
            }
        }
    }

    /// Checks the exported file and calls `finish`. Does both again if the disk was renamed meanwhile, even
    /// without an error: `finish` leaves out some steps if they fail.
    private static func check(_ name: String, in work: FollowedItem, for folder: FollowedItem,
                              finish: (URL) async throws -> Void) async throws {
        while true {
            let place = try await work.currentURL
            let file = place.appendingPathComponent(name)
            var failure: Error?
            do {
                // The system reports no error if it saves a file without picture and sound.
                let types = try await AVURLAsset(url: file).load(.tracks).map(\.mediaType)
                guard types.contains(where: [.video, .audio, .muxed].contains) else {
                    throw ExportError.noPictureOrSound
                }
                try await finish(file)
            } catch {
                failure = error
            }
            let newPlace = try await work.currentURL
            if newPlace == place || Task.isCancelled {
                guard let failure else { return }
                // The file can be in the export folder, and gone with it.
                if !Task.isCancelled { try await checkExists(folder) }
                throw failure
            }
        }
    }

    /// Runs a session to its end. Throws if it failed or was cancelled.
    private static func run(_ session: AVAssetExportSession, asset: AVAsset, source: FollowedItem?,
                            fileType: AVFileType, progress: @escaping @Sendable (Double) -> Void) async throws {
        try Task.checkCancellation()
        let run = ExportRun(session)
        let poller = Task.detached {
            while !Task.isCancelled {
                progress(run.progress)
                try? await Task.sleep(nanoseconds: 100_000_000)
            }
        }
        defer { poller.cancel() }

        await withTaskCancellationHandler {
            await run.start()
        } onCancel: {
            // The session may take forever to end. Another export may show its progress by then.
            poller.cancel()
            // Not on the caller's thread, often the main one: it could wait for a volume that
            // doesn't respond.
            DispatchQueue(label: "ExportRun", qos: .userInitiated).async { run.cancel() }
        }
        guard session.status != .completed else { return }
        // A session cancelled around its start may end as `.failed`, not `.cancelled`.
        if session.status == .cancelled || Task.isCancelled { throw CancellationError() }
        // The system's message is about an invalid “sample cursor”. It's the same whether frames
        // are missing from the file or all of it, as when its disk was disconnected.
        if (session.error as? AVError)?.code == .invalidSampleCursor {
            if let source { try await checkCanRead(source.currentURL) }
            throw ExportError.incompleteVideo
        }
        // `supportedFileTypes` doesn't depend on the streams, so they may still not fit. Only
        // asked after a failure, so that a wrong answer can't block an export that works, and
        // only for the matching error, so that others, such as a full disk, are still shown.
        if fileType != .mov, (session.error as? AVError)?.code == .operationNotSupportedForAsset,
           await !fits(asset, fileType) {
            throw ExportError.unsupportedFileType(fileType)
        }
        throw session.error ?? ExportError.failed
    }

    /// The file of a video, or of the one that a composition was made from.
    private static func sourceURL(of asset: AVAsset) -> URL? {
        if let asset = asset as? AVURLAsset { return asset.url }
        return (asset as? AVComposition)?.tracks.lazy.flatMap(\.segments).compactMap(\.sourceURL).first
    }

    /// Throws if the file can't be read, as when its disk was disconnected.
    private static func checkCanRead(_ file: URL) async throws {
        guard try await BlockingIO.run({ _ in canRead(file) }) else {
            throw ExportError.unreadableVideo(file.shownName)
        }
    }

    static func canRead(_ file: URL) -> Bool {
        guard let handle = try? FileHandle(forReadingFrom: file) else { return false }
        defer { try? handle.close() }
        return (try? handle.read(upToCount: 1))?.isEmpty == false
    }

    /// Throws if the folder of `url` can't be written to, which would otherwise only show once
    /// a long export has finished. Creates a file to find out: permission bits alone don't tell,
    /// for example on network volumes or in folders protected by the system.
    private static func checkCanCreateFile(at url: URL) throws {
        let folder = url.deletingLastPathComponent()
        // Some shared folders let files be added but not deleted. The one made here would stay.
        if access(folder.path, Int32(_RMFILE_OK)) != 0, FileManager.default.isWritableFile(atPath: folder.path) {
            return
        }
        let probe = folder.appendingPathComponent(".kerf-\(UUID().uuidString)")
        do {
            try Data().write(to: probe, options: .withoutOverwriting)
        } catch CocoaError.fileNoSuchFile {
            throw ExportError.folderNotFound(folder.shownName)
        } catch let error as CocoaError {
            // The message names the file, which should be the one being exported.
            throw CocoaError(error.code, userInfo: [NSFilePathErrorKey: url.path, NSUnderlyingErrorKey: error])
        }
        try? FileManager.default.removeItem(at: probe)
    }

    /// Throws if the export folder is gone, or was moved or renamed.
    private static func checkExists(_ folder: FollowedItem) async throws {
        try await BlockingIO.runToEnd {
            let place = folder.url
            guard FileManager.default.fileExists(atPath: place.path) else {
                throw ExportError.folderNotFound(place.shownName)
            }
        }
    }

    /// Moves a finished export from `work` to `folder` without overwriting, taking another name if needed.
    /// Once cancelled, it leaves no file there: the caller may have stopped waiting for it.
    private static func moveIntoPlace(_ name: String, from work: FollowedItem, to folder: FollowedItem,
                                      suffix: String) async throws -> URL {
        var newName = name
        let destination: URL
        while true {
            try Task.checkCancellation()
            do {
                destination = try await BlockingIO.runToEnd { [newName] in
                    try folder.whereItIs { folder in
                        let destination = folder.appendingPathComponent(newName)
                        try FileManager.default.moveItem(at: work.url.appendingPathComponent(name), to: destination)
                        return destination
                    }
                }
                break
            } catch let error as CocoaError where error.code == .fileNoSuchFile {
                // The folder may have been moved or renamed during the export.
                try await checkExists(folder)
                throw error
            } catch CocoaError.fileWriteFileExists {
                let url = URL(fileURLWithPath: name)
                let base = url.deletingPathExtension().lastPathComponent
                // A number may follow the suffix.
                let baseEnd = base.range(of: suffix, options: .backwards)?.lowerBound ?? base.endIndex
                newName = try await BlockingIO.runToEnd {
                    uniqueURL(in: folder.url, baseName: String(base[..<baseEnd]), suffix: suffix,
                              ext: url.pathExtension).lastPathComponent
                }
            }
        }
        // If it can't be deleted, it counts as saved.
        if Task.isCancelled, (try? await BlockingIO.runToEnd { [newName] in
            try folder.whereItIs { try FileManager.default.removeItem(at: $0.appendingPathComponent(newName)) }
        }) != nil {
            throw CancellationError()
        }
        return destination
    }
}

extension URL {
    /// The name of the file as the Finder shows it: a slash there is a colon on disk.
    var shownName: String { lastPathComponent.replacingOccurrences(of: ":", with: "/") }

    /// The same for its whole path.
    var shownPath: String { path(percentEncoded: false).replacingOccurrences(of: ":", with: "/") }
}

/// Hands a value that only one thread may use at a time over to another one. The one that had it must no longer use
/// it, or wait until the other one is done.
private struct Handover<Value>: @unchecked Sendable {
    let value: Value
}

/// Starts and cancels an export session without letting the two overlap. Starting a session
/// after `cancelExport()` raises an Objective-C exception, which Swift can't catch.
private final class ExportRun: @unchecked Sendable {
    private let session: AVAssetExportSession
    private let lock = NSLock()
    private var isStarted = false
    private var isCancelled = false

    init(_ session: AVAssetExportSession) { self.session = session }

    /// Without the lock: cancelling may hold it for long, waiting for a volume that doesn't respond.
    var progress: Double { Double(session.progress) }

    /// Runs the session to its end, or returns at once if it was already cancelled.
    func start() async {
        await withCheckedContinuation { continuation in
            lock.lock()
            defer { lock.unlock() }
            guard !isCancelled else {
                continuation.resume()
                return
            }
            isStarted = true
            session.exportAsynchronously { continuation.resume() }
        }
    }

    func cancel() {
        lock.lock()
        defer { lock.unlock() }
        isCancelled = true
        if isStarted { session.cancelExport() }
    }
}
