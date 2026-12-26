import AVFoundation
import Testing
@testable import Kerf

struct MediaSummaryTests {
    /// Pixels that aren't square make the width fractional.
    @Test func sizesAreRounded() {
        #expect(MediaSummary.picture(codec: "H.264", size: CGSize(width: 872.727, height: 480), fps: nil)
                == "H.264 873×480")
        #expect(MediaSummary.picture(codec: "H.264", size: CGSize(width: -1080, height: 1920), fps: 25)
                == "H.264 1080×1920 25 fps")
    }

    /// Such as one frame an hour.
    @Test func aFrameRateThatRoundsToZeroIsLeftOut() {
        #expect(MediaSummary.picture(codec: "H.264", size: CGSize(width: 640, height: 480), fps: 1.0 / 3600)
                == "H.264 640×480")
        #expect(MediaSummary.picture(codec: "H.264", size: CGSize(width: 640, height: 480), fps: 0.001)
                == "H.264 640×480 \(0.001.formatted()) fps")
    }

    /// Some old codecs have codes with control characters.
    @Test func unknownCodecsHaveReadableNames() {
        #expect(MediaSummary.codecName(kAudioFormatDVIIntelIMA) == "?")
        #expect(MediaSummary.codecName(kAudioFormatMPEGLayer3) == ".mp3")
        #expect(MediaSummary.codecName(kAudioFormatQUALCOMM) == "Qclp")
    }
}
