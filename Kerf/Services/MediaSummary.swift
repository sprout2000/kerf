import AVFoundation

/// The short description of a video that is shown below the segments.
enum MediaSummary {
    /// The codecs of the video and audio tracks, with the size and frame rate of the pictures. Alternate sound that is
    /// turned off counts too, as exports keep it.
    static func describe(_ asset: AVAsset) async -> String {
        let tracks = (try? await asset.load(.tracks)) ?? []
        var parts: [String] = []
        let allShownVideo = (try? await shownVideoTracks(in: tracks)) ?? tracks.filter { $0.mediaType == .video }
        // Without pictures of chapters, unless they come first: that's the track that the app uses.
        let chapters = (try? await Exporter.chapterTrackIDs(of: asset)) ?? []
        let shownVideo = allShownVideo.filter { $0 == allShownVideo.first || !chapters.contains($0.trackID) }
        for track in tracks where track.mediaType != .video || shownVideo.contains(track) {
            guard let loaded = try? await track.load(.formatDescriptions, .naturalSize, .preferredTransform),
                  let format = loaded.0.first
            else { continue }
            // Several if clips were joined without encoding them again.
            let codec = loaded.0.map { codecName(CMFormatDescriptionGetMediaSubType($0)) }
                .reduce(into: [String]()) { if !$0.contains($1) { $0.append($1) } }
                .joined(separator: "/")
            switch track.mediaType {
            case .video:
                // Some files don't say how large the track is.
                let size = loaded.1 == .zero ? format.presentationDimensions()
                    : await shownSize(of: track, loaded.1, format)
                let rect = CGRect(origin: .zero, size: size).applying(loaded.2)
                parts.append(picture(codec: codec, size: rect.size, fps: try? await FrameStepper.frameRate(of: track)))
            case .audio:
                parts.append(codec)
            default:
                break
            }
        }
        return parts.joined(separator: " · ")
    }

    /// The size with square pixels, before any rotation. `natural` is what the system says, which leaves out the shape of
    /// the pixels only for transport streams.
    static func shownSize(of track: AVAssetTrack, _ natural: CGSize, _ format: CMFormatDescription?) async -> CGSize {
        guard let shown = format?.presentationDimensions(), shown != natural,
              (try? await TransportStream.isStream(track)) == true else { return natural }
        return shown
    }

    /// Without disabled ones, such as those with pictures of chapters. If all are disabled, the first one is shown.
    static func shownVideoTracks(in tracks: [AVAssetTrack]) async throws -> [AVAssetTrack] {
        let video = tracks.filter { $0.mediaType == .video }
        var enabled: [AVAssetTrack] = []
        for track in video where try await track.load(.isEnabled) { enabled.append(track) }
        return enabled.isEmpty ? Array(video.prefix(1)) : enabled
    }

    static func picture(codec: String, size: CGSize, fps: Double?) -> String {
        // Fractional if the pixels aren't square.
        let text = "\(codec) \(Int(abs(size.width).rounded()))×\(Int(abs(size.height).rounded()))"
        // Three digits tell 23.976 from 24. Less would be shown as 0, such as one frame an hour.
        guard let fps, fps >= 0.001 else { return text }
        return text + " \(fps.formatted(.number.precision(.fractionLength(0...3)))) fps"
    }

    static func codecName(_ code: FourCharCode) -> String {
        switch code {
        case kCMVideoCodecType_H264: return "H.264"
        case kCMVideoCodecType_HEVC, kCMVideoCodecType_HEVCWithAlpha: return "HEVC"
        case kCMVideoCodecType_AppleProRes422, kCMVideoCodecType_AppleProRes422HQ,
             kCMVideoCodecType_AppleProRes422LT, kCMVideoCodecType_AppleProRes422Proxy,
             kCMVideoCodecType_AppleProRes4444, kCMVideoCodecType_AppleProRes4444XQ: return "ProRes"
        case kCMVideoCodecType_AV1: return "AV1"
        case kCMVideoCodecType_VP9: return "VP9"
        case kCMVideoCodecType_MPEG2Video: return "MPEG-2"
        case kCMVideoCodecType_MPEG4Video: return "MPEG-4"
        case kAudioFormatMPEG4AAC, kAudioFormatMPEG4AAC_LD, kAudioFormatMPEG4AAC_ELD, kAudioFormatMPEG4AAC_HE,
             kAudioFormatMPEG4AAC_HE_V2: return "AAC"
        case kAudioFormatMPEGLayer2: return "MP2"
        case kAudioFormatMPEGLayer3: return "MP3"
        case kAudioFormatOpus: return "Opus"
        case kAudioFormatFLAC: return "FLAC"
        case kAudioFormatLinearPCM: return "PCM"
        case kAudioFormatAppleLossless: return "ALAC"
        case kAudioFormatAC3: return "AC-3"
        case kAudioFormatEnhancedAC3: return "E-AC-3"
        default:
            let bytes = [24, 16, 8, 0].map { UInt8((code >> $0) & 0xFF) }
            // Some old codecs have numbers instead of letters.
            guard bytes.allSatisfy((0x20...0x7E).contains) else { return "?" }
            return String(decoding: bytes, as: UTF8.self).trimmingCharacters(in: .whitespaces)
        }
    }
}
