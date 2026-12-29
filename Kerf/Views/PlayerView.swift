import AVFoundation
import SwiftUI

/// Only shows the video. `AVPlayerView` would also let scrolling, its own keys and the media keys
/// change the time or play, even while the model doesn't allow it.
struct PlayerView: NSViewRepresentable {
    @EnvironmentObject private var model: EditorModel

    func makeNSView(context: Context) -> PlayerLayerView {
        PlayerLayerView(player: model.player)
    }

    func updateNSView(_ view: PlayerLayerView, context: Context) {}
}

final class PlayerLayerView: NSView {
    private let player: AVPlayer

    init(player: AVPlayer) {
        self.player = player
        super.init(frame: .zero)
        wantsLayer = true
        setAccessibilityElement(true)
        setAccessibilityRole(.image)
        setAccessibilityLabel(String(localized: "Video", comment: "VoiceOver label of the picture of the video."))
    }

    override func makeBackingLayer() -> CALayer {
        let layer = AVPlayerLayer(player: player)
        layer.videoGravity = .resizeAspect
        return layer
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
}
