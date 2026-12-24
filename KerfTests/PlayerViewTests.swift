import AVFoundation
import SwiftUI
import Testing
@testable import Kerf

/// The video only shows the frame: everything that plays or seeks has to go through the model.
@MainActor
struct PlayerViewTests {
    let model = EditorModel()
    let source: URL
    let view: NSView
    let window: NSWindow

    init() async throws {
        source = try await TestVideo.make(seconds: 2)
        view = NSHostingView(rootView: PlayerView().environmentObject(model))
        window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 300, height: 200),
                          styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = view
        window.orderFront(nil)
        await model.load(source)
        view.layoutSubtreeIfNeeded()
        try await wait(for: "the video") { [model] in model.player.currentItem?.status == .readyToPlay }
    }

    private func close() {
        window.close()
        try? FileManager.default.removeItem(at: source)
    }

    private func descendants(of view: NSView) -> [NSView] {
        view.subviews.flatMap { [$0] + descendants(of: $0) }
    }

    @Test func theVideoIsShown() throws {
        defer { close() }
        let layers = descendants(of: view).compactMap { $0.layer as? AVPlayerLayer }
        let layer = try #require(layers.first)
        #expect(layer.player === model.player)
        #expect(layer.videoGravity == .resizeAspect)
        #expect(layer.bounds.size == view.bounds.size)

        window.setContentSize(CGSize(width: 400, height: 250))
        view.layoutSubtreeIfNeeded()
        #expect(layer.bounds.size == CGSize(width: 400, height: 250))
        // The video would lag behind the window.
        #expect(layer.animationKeys() == nil)
    }

    @Test func scrollingDoesNotSeek() async throws {
        defer { close() }
        let target = try #require(view.hitTest(CGPoint(x: 150, y: 100)))
        // Began, changed and ended, as on a trackpad.
        for phase: Int64 in [1, 2, 2, 2, 2, 4] {
            let event = try #require(CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 2,
                                             wheel1: 0, wheel2: phase == 4 ? 0 : -40, wheel3: 0))
            event.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1)
            event.setIntegerValueField(.scrollWheelEventScrollPhase, value: phase)
            target.scrollWheel(with: try #require(NSEvent(cgEvent: event)))
            try await Task.sleep(for: .milliseconds(20))
        }
        try await Task.sleep(for: .milliseconds(300))
        #expect(model.player.currentTime().seconds == 0)
    }

    /// Otherwise it would get keys such as J, K and L.
    @Test func theVideoCannotHaveTheFocus() {
        defer { close() }
        let focusable = descendants(of: view).filter(\.acceptsFirstResponder)
        #expect(focusable.isEmpty)
    }
}
