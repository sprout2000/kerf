import Foundation
import Testing
@testable import Kerf

struct BlockingReadTests {
    @Test func resultsAndErrorsArePassedOn() async throws {
        #expect(try await BlockingRead.run { _ in 1 } == 1)
        await #expect(throws: CocoaError.self) {
            try await BlockingRead.run { _ in throw CocoaError(.fileReadUnknown) }
        }
    }

    /// As when another video is opened while the volume of the first one doesn't respond.
    @Test(.timeLimit(.minutes(1))) func cancellingDoesNotWaitForABlockedRead() async {
        let volume = DispatchSemaphore(value: 0)
        let (started, start) = AsyncStream.makeStream(of: Void.self)
        let (stopped, stop) = AsyncStream.makeStream(of: Bool.self)
        let task = Task {
            try await BlockingRead.run { isCancelled in
                start.yield()
                volume.wait()
                stop.yield(isCancelled())
            }
        }
        _ = await started.first { _ in true }
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }

        // Once the volume responds again, the read finds out and can stop.
        volume.signal()
        #expect(await stopped.first { _ in true } == true)
    }

    @Test func aCancelledTaskReadsNothing() async {
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            try await BlockingRead.run { _ in Issue.record("Read after being cancelled") }
        }
        await #expect(throws: CancellationError.self) { try await task.value }
    }

    @Test(.timeLimit(.minutes(1))) func blockedReadsDoNotHoldUpOtherTasks() async throws {
        let volume = DispatchSemaphore(value: 0)
        let count = ProcessInfo.processInfo.activeProcessorCount * 2
        let (started, start) = AsyncStream.makeStream(of: Void.self)
        let reads = (0..<count).map { _ in
            Task {
                try await BlockingRead.run { _ in
                    start.yield()
                    volume.wait()
                }
            }
        }
        for await _ in started.prefix(count) {}
        #expect(await Task.detached { true }.value)

        for _ in reads { volume.signal() }
        for read in reads { try await read.value }
    }
}
