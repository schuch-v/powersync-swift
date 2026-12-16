import Foundation

/// Thrown when an operation guarded by ``withTimeout(seconds:_:)`` takes too long.
struct TimedOutError: Error, CustomStringConvertible {
    let seconds: TimeInterval

    var description: String {
        "The operation did not finish within \(seconds) seconds"
    }
}

/// Runs `operation`, throwing ``TimedOutError`` if it does not finish within `seconds`.
///
/// Tests that wait for something to happen should use this instead of relying on the suite's
/// time limit, so that a hang fails with a message naming the operation.
func withTimeout<T: Sendable>(
    seconds: TimeInterval,
    _ operation: @escaping @Sendable () async throws -> T
) async throws -> T {
    try await withThrowingTaskGroup(of: T.self) { group in
        group.addTask { try await operation() }
        group.addTask {
            try await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
            throw TimedOutError(seconds: seconds)
        }
        defer { group.cancelAll() }

        return try await group.next()!
    }
}

/// Completes with `task`'s result, or with ``TimedOutError`` once `seconds` have passed,
/// whichever comes first. Unlike ``withTimeout(seconds:_:)`` this never waits for `task` itself,
/// so a task that does not finish, or does not respond to cancellation, cannot hold the caller
/// up.
func taskResult<T: Sendable>(of task: Task<T, any Error>, within seconds: TimeInterval) async throws -> T {
    let first = FirstResult<T>()
    return try await withCheckedThrowingContinuation { continuation in
        first.install(continuation)
        Task { first.finish(await task.result) }
        Task {
            try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
            first.finish(.failure(TimedOutError(seconds: seconds)))
        }
    }
}

/// Whether `task` finishes within `seconds`, whatever its result.
func finishes<T: Sendable>(_ task: Task<T, any Error>, within seconds: TimeInterval) async -> Bool {
    do {
        _ = try await taskResult(of: task, within: seconds)
        return true
    } catch {
        return false
    }
}

/// Keeps the first result offered to it, and hands it to the continuation once there is one.
private final class FirstResult<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<T, any Error>?
    private var result: Result<T, any Error>?

    func install(_ continuation: CheckedContinuation<T, any Error>) {
        lock.lock()
        if let result {
            lock.unlock()
            continuation.resume(with: result)
        } else {
            self.continuation = continuation
            lock.unlock()
        }
    }

    func finish(_ result: Result<T, any Error>) {
        lock.lock()
        guard self.result == nil else {
            lock.unlock()
            return
        }
        self.result = result
        let continuation = self.continuation
        self.continuation = nil
        lock.unlock()
        continuation?.resume(with: result)
    }
}

/// A one-shot signal a handler running on another thread, or in another task, can wait for.
final class Latch: @unchecked Sendable {
    private let condition = NSCondition()
    private var isOpen = false

    func open() {
        condition.lock()
        isOpen = true
        condition.broadcast()
        condition.unlock()
    }

    /// Whether the latch has been opened.
    var isOpened: Bool {
        condition.lock()
        defer { condition.unlock() }
        return isOpen
    }

    /// Returns `false` if the latch is still closed after `timeout`.
    @discardableResult
    func wait(timeout: TimeInterval) -> Bool {
        condition.lock()
        defer { condition.unlock() }

        let deadline = Date().addingTimeInterval(timeout)
        while !isOpen {
            if !condition.wait(until: deadline) {
                return isOpen
            }
        }
        return true
    }
}
