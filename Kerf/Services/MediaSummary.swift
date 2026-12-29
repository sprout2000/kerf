import AVFoundation

/// The short description of a video that is shown below the segments.
enum MediaSummary {
    /// The codecs of the video and audio tracks, including alternate sound, which exports keep. With the size and frame rate of the pictures.
    static func describe(_ tracks: [AVAssetTrack]) async -> String {
        var parts: [String] = []
        let shownVideo = (try? await shownVideoTracks(in: tracks)) ?? tracks
        for track in tracks where track.mediaType != .video || shownVideo.contains(track) {
            guard let loaded = try? await track.load(.formatDescriptions, .naturalSize, .preferredTransform),
                  let format = loaded.0.first
            else { continue }
            var (size, transform) = (loaded.1, loaded.2)
            // Several if clips were joined without encoding them again.
            var codecs: [String] = []
            for name in loaded.0.map({ codecName(CMFormatDescriptionGetMediaSubType($0)) }) where !codecs.contains(name) {
                codecs.append(name)
            }
            let codec = codecs.joined(separator: "/")
            switch track.mediaType {
            case .video:
                // The system leaves out the shape of the pixels only for these.
                if (try? await TransportStream.isStream(track)) == true { size = format.presentationDimensions() }
                let rect = CGRect(origin: .zero, size: size).applying(transform)
                parts.append(picture(codec: codec, size: rect.size, fps: try? await FrameStepper.frameRate(of: track)))
            case .audio:
                parts.append(codec)
            default:
                break
            }
        }
        return parts.joined(separator: " · ")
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
        case kAudioFormatMPEG4AAC: return "AAC"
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
