import AVFoundation

/// The short description of a video that is shown below the segments.
enum MediaSummary {
    /// The codecs of the video and audio tracks, with the size and frame rate of the pictures.
    static func describe(_ tracks: [AVAssetTrack]) async -> String {
        var parts: [String] = []
        for track in tracks {
            guard let loaded = try? await track.load(.formatDescriptions, .naturalSize, .preferredTransform),
                  let format = loaded.0.first
            else { continue }
            let (size, transform) = (loaded.1, loaded.2)
            let codec = codecName(CMFormatDescriptionGetMediaSubType(format))
            switch track.mediaType {
            case .video:
                let rect = CGRect(origin: .zero, size: size).applying(transform)
                var part = "\(codec) \(Int(abs(rect.width)))×\(Int(abs(rect.height)))"
                if let fps = try? await FrameStepper.frameRate(of: track) {
                    // Three digits tell 23.976 from 24.
                    part += " \(fps.formatted(.number.precision(.fractionLength(0...3)))) fps"
                }
                parts.append(part)
            case .audio:
                parts.append(codec)
            default:
                break
            }
        }
        return parts.joined(separator: " · ")
    }

    private static func codecName(_ code: FourCharCode) -> String {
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
            return (String(bytes: bytes, encoding: .ascii) ?? "?").trimmingCharacters(in: .whitespaces)
        }
    }
}
