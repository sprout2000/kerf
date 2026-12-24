import Foundation

/// Runs work that may block for long, such as reading from a network volume that doesn't respond,
/// on a thread of its own. Swift's own threads are few: blocked ones would hold up other tasks.
///
/// Cancelling the caller ends its wait at once. The work can't be interrupted, so it goes on
/// until it next checks `isCancelled`, and its result is dropped.
final class BlockingRead<Output>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Output, any Error>?
    private var cancelled = false

    var isCancelled: Bool { lock.withLock { cancelled } }

    private init() {}

    static func run(_ work: @escaping (BlockingRead) throws -> Output) async throws -> Output {
        let read = BlockingRead()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { read.start(work, resuming: $0) }
        } onCancel: {
            read.cancel()
        }
    }

    private func start(_ work: @escaping (BlockingRead) throws -> Output,
                       resuming continuation: CheckedContinuation<Output, any Error>) {
        let isCancelled = lock.withLock {
            if !cancelled { self.continuation = continuation }
            return cancelled
        }
        guard !isCancelled else { return continuation.resume(throwing: CancellationError()) }
        DispatchQueue(label: "BlockingRead", qos: .userInitiated).async {
            self.finish(with: Result { try work(self) })
        }
    }

    private func cancel() {
        lock.withLock { cancelled = true }
        finish(with: .failure(CancellationError()))
    }

    /// Only the first result counts.
    private func finish(with result: Result<Output, any Error>) {
        let continuation = lock.withLock {
            defer { self.continuation = nil }
            return self.continuation
        }
        continuation?.resume(with: result)
    }
}
