import Foundation
import os
import Testing
@testable import Kerf

struct BlockingIOTests {
    @Test func resultsAndErrorsArePassedOn() async throws {
        #expect(try await BlockingIO.run { _ in 1 } == 1)
        await #expect(throws: CocoaError.self) {
            try await BlockingIO.run { _ in throw CocoaError(.fileReadUnknown) }
        }
    }

    /// As when another video is opened while the volume of the first one doesn't respond.
    @Test(.timeLimit(.minutes(1))) func cancellingDoesNotWaitForABlockedRead() async {
        let volume = DispatchSemaphore(value: 0)
        let (started, start) = AsyncStream.makeStream(of: Void.self)
        let (stopped, stop) = AsyncStream.makeStream(of: Bool.self)
        let task = Task {
            try await BlockingIO.run { isCancelled in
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
            _ = try await BlockingIO.run { _ in Issue.record("Read after being cancelled") }
        }
        await #expect(throws: CancellationError.self) { try await task.value }
    }

    @Test func aCancelledTaskStartsNothingToCleanUp() async {
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            _ = try await BlockingIO.run(givingUpAfter: .seconds(60)) { Issue.record("Started after being cancelled") }
        }
        await #expect(throws: CancellationError.self) { try await task.value }
    }

    @Test(.timeLimit(.minutes(1))) func blockedReadsDoNotHoldUpOtherTasks() async throws {
        let volume = DispatchSemaphore(value: 0)
        let count = ProcessInfo.processInfo.activeProcessorCount * 2
        let (started, start) = AsyncStream.makeStream(of: Void.self)
        let reads = (0..<count).map { _ in
            Task {
                try await BlockingIO.run { _ in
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

    @Test func cleaningUpIsWaitedForWithinTheLimit() async {
        let (started, start) = AsyncStream.makeStream(of: Void.self)
        let isCleanedUp = OSAllocatedUnfairLock(initialState: false)
        let task = Task {
            try await BlockingIO.run(givingUpAfter: .seconds(60)) {
                start.yield()
                try? await Task.sleep(for: .seconds(60))
                try await BlockingIO.runToEnd {
                    Thread.sleep(forTimeInterval: 0.1)
                    isCleanedUp.withLock { $0 = true }
                }
                try Task.checkCancellation()
            }
        }
        _ = await started.first { _ in true }
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(isCleanedUp.withLock { $0 })
    }

    @Test func cleaningUpIsNotWaitedForBeyondTheLimit() async throws {
        let volume = StuckVolume()
        defer { volume.release() }
        let task = Task {
            try await BlockingIO.run(givingUpAfter: .milliseconds(100)) {
                try await BlockingIO.runToEnd { volume.block() }
            }
        }
        try await wait(for: "work") { volume.wasAsked }
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(!volume.hasAnswered)
    }

    /// Such as a check that still matters then.
    @Test func workCanGoOnAfterCancellingUntilTheLimit() async throws {
        func run(_ work: Duration, limit: Duration) async throws -> Bool {
            let task = Task {
                // Cancelled before it starts.
                try? await Task.sleep(for: .seconds(60))
                return try await BlockingIO.run(givingUpAfter: limit, cancelsAtOnce: false) {
                    try? await Task.sleep(for: work)
                    return Task.isCancelled
                }
            }
            task.cancel()
            return try await task.value
        }
        #expect(try await !run(.milliseconds(100), limit: .seconds(60)))
        await #expect(throws: CancellationError.self) { try await run(.seconds(60), limit: .milliseconds(100)) }
    }
}
