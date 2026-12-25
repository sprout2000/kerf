import AppKit
import SwiftUI
import Testing
@testable import Kerf

@MainActor
struct LoadingViewTests {
    private func file(_ name: String) -> URL { URL(fileURLWithPath: "/nonexistent/\(name).mov") }

    /// The view grows by the explanation. The next file, or the same one when it's
    /// opened again, may be on a disk that responds.
    @Test(arguments: ["a", "b"])
    func aSlowDiskIsExplainedAfterAWhileEachTime(next: String) async throws {
        let (window, view) = makeWindow(showing: LoadingView(url: file("a"), attempt: 1, patience: .milliseconds(300)),
                                        width: 600, height: 200)
        let hosting = try #require(view as? NSHostingView<LoadingView>)
        window.orderFront(nil)
        defer { window.close() }
        #expect(hosting.fittingSize.height == 0, "It would flicker")
        try await wait(for: "name") { hosting.fittingSize.height > 0 }
        let height = hosting.fittingSize.height
        try await wait(for: "explanation") { hosting.fittingSize.height > height + 10 }

        hosting.rootView = LoadingView(url: file(next), attempt: 2, patience: .seconds(60))
        try await wait(for: "start") { hosting.fittingSize.height == 0 }
        try await wait(for: "name") { hosting.fittingSize.height > 0 }
        #expect(hosting.fittingSize.height == height, "Not explained yet")
    }
}
