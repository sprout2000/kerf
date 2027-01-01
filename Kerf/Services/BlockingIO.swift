import Foundation
import os

/// Runs work that may block for long, such as using a file on a network volume that doesn't respond,
/// on a thread of its own. Swift's own threads are few: blocked ones would hold up other tasks.
enum BlockingIO {
    /// Cancelling the caller ends its wait at once. The work can't be interrupted, so it goes on
    /// until it next checks `isCancelled`, and its result is dropped. So don't write files in a
    /// task that may be cancelled: they could still appear afterwards. `runToEnd` is for that.
    static func run<Output: Sendable>(_ work: @escaping @Sendable (_ isCancelled: () -> Bool) throws -> Output)
        async throws -> Output {
        try Task.checkCancellation()
        let cancelled = OSAllocatedUnfairLock(initialState: false)
        let (results, result) = AsyncThrowingStream.makeStream(of: Output.self)
        result.onTermination = { reason in
            if case .cancelled = reason { cancelled.withLock { $0 = true } }
        }
        DispatchQueue(label: "BlockingIO", qos: .userInitiated).async {
            do {
                result.yield(try work { cancelled.withLock { $0 } })
                result.finish()
            } catch {
                result.finish(throwing: error)
            }
        }
        for try await output in results { return output }
        // Only a cancelled stream ends without a result.
        throw CancellationError()
    }

    /// Like `run`, but waits for the work even if the caller is cancelled, so that it can clean up.
    static func runToEnd<Output: Sendable>(_ work: @escaping @Sendable () throws -> Output) async throws -> Output {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue(label: "BlockingIO", qos: .userInitiated).async {
                continuation.resume(with: Result(catching: work))
            }
        }
    }

    /// Runs a task that cleans up when it's cancelled. Cancelling the caller cancels the task and
    /// waits for it, but no longer than `limit`. After that it goes on by itself. With `cancelsAtOnce` false, the
    /// task is only cancelled after `limit`, and also started if the caller is cancelled already.
    static func run<Output: Sendable>(givingUpAfter limit: Duration, cancelsAtOnce: Bool = true,
                                      _ operation: @escaping @Sendable () async throws -> Output) async throws -> Output {
        if cancelsAtOnce { try Task.checkCancellation() }
        let (results, result) = AsyncThrowingStream.makeStream(of: Output.self)
        let task = Task {
            do {
                result.yield(try await operation())
                result.finish()
            } catch {
                result.finish(throwing: error)
            }
        }
        let wait = Task {
            for try await output in results { return output }
            // Only a cancelled wait ends without a result.
            throw CancellationError()
        }
        return try await withTaskCancellationHandler {
            try await wait.value
        } onCancel: {
            if cancelsAtOnce { task.cancel() }
            Task {
                // The time that the Mac sleeps doesn't count: nothing is cleaned up then.
                try? await Task.sleep(for: limit, clock: .suspending)
                // First, so that the result of a task that was stopped doesn't count.
                wait.cancel()
                task.cancel()
            }
        }
    }
}
