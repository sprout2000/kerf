import AppKit
import SwiftUI
import Testing
@testable import Kerf

@MainActor
struct LoadingViewTests {
    private func file(_ name: String) -> URL { URL(fileURLWithPath: "/nonexistent/\(name).mov") }

    /// The view grows by the explanation.
    @Test func aSlowDiskIsExplainedAfterAWhile() async throws {
        let (window, view) = makeWindow(showing: LoadingView(url: file("a"), patience: .milliseconds(300)),
                                        width: 600, height: 200)
        window.orderFront(nil)
        defer { window.close() }
        #expect(view.fittingSize.height == 0, "It would flicker")
        try await wait(for: "name") { view.fittingSize.height > 0 }
        let height = view.fittingSize.height
        try await wait(for: "explanation") { view.fittingSize.height > height + 10 }
    }

    @Test func anotherFileGetsItsOwnTime() async throws {
        let hosting = NSHostingView(rootView: LoadingView(url: file("a"), patience: .milliseconds(300)))
        let (window, _) = makeWindow(showing: EmptyView(), width: 600, height: 200)
        window.contentView = hosting
        window.orderFront(nil)
        defer { window.close() }
        try await wait(for: "name") { hosting.fittingSize.height > 0 }
        let height = hosting.fittingSize.height
        try await wait(for: "explanation") { hosting.fittingSize.height > height + 10 }

        hosting.rootView = LoadingView(url: file("b"), patience: .seconds(60))
        try await wait(for: "start") { hosting.fittingSize.height == 0 }
        try await wait(for: "name") { hosting.fittingSize.height > 0 }
        #expect(hosting.fittingSize.height == height, "Not explained yet")
    }
}
