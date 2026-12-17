import AVKit
import SwiftUI

struct PlayerView: NSViewRepresentable {
    @EnvironmentObject private var model: EditorModel

    func makeNSView(context: Context) -> AVPlayerView {
        let view = AVPlayerView()
        view.player = model.player
        view.controlsStyle = .none
        view.videoGravity = .resizeAspect
        view.showsFullScreenToggleButton = false
        return view
    }

    func updateNSView(_ view: AVPlayerView, context: Context) {
        if view.player !== model.player {
            view.player = model.player
        }
    }
}
