import AsyncAlgorithms
@testable import PowerSync
import Testing

@Suite
struct MergeItemSequenceTest {
    private let source = AsyncThrowingChannel<(), any Error>()

    private func generateMerged() -> MergeItemSequence<AsyncThrowingChannel<(), any Error>> {
        MergeItemSequence(inner: source)
    }

    @Test func canReceiveItem() async throws {
        let items = generateMerged().makeAsyncIterator()
        async let didReceive = items.next()
        await source.send(())
        try #require(await didReceive)
    }

    @Test @MainActor func mergesItems() async throws {
        let source = ControlledSource()
        let items = MergeItemSequence(inner: source).makeAsyncIterator()

        source.send()
        source.send()
        source.send()
        // Wait until all three have been handed to the sequence: it has processed them once it
        // asks for a fourth item.
        try await waitForPulls(4, of: source)

        // The three items are merged into a single event.
        try #require(await items.next())

        // No second event follows the burst: the next call waits for a fresh item. A duplicate
        // would be handed over at once, so a call that is still waiting after the window has
        // not been given one.
        let second = Task { try await items.next() }
        #expect(await finishes(second, within: 0.25) == false, "the burst was delivered twice")

        // An item sent later is a new event.
        source.send()
        #expect(try await taskResult(of: second, within: 5) != nil)

        // Nothing is left over from it either. This matters for the end below: the sequence
        // drops an event that is still pending when its source finishes, so a `nil` would say
        // nothing if this call were not waiting.
        let third = Task { try await items.next() }
        #expect(await finishes(third, within: 0.25) == false, "the fresh item was delivered twice")

        // With no items left, the sequence ends instead of reporting one.
        source.finish()
        #expect(try await taskResult(of: third, within: 5) == nil)
    }

    /// Waits for the sequence to ask its source for its `count`-th item, within a bound.
    private func waitForPulls(_ count: Int, of source: ControlledSource) async throws {
        try await withTimeout(seconds: 5) { await source.waitForPulls(count) }
    }

    @Test func reportsErrors() async throws {
        let items = generateMerged().makeAsyncIterator()
        await source.fail(PowerSyncError.operationFailed(message: "error for test"))
        await #expect(throws: PowerSyncError.self) { try await items.next() }
    }

    @Test func reportsErrorsToSlowListener() async throws {
        let items = generateMerged().makeAsyncIterator()
        await source.fail(PowerSyncError.operationFailed(message: "error for test"))
        for _ in 0...100 {
            await Task.yield()
        }
        await #expect(throws: PowerSyncError.self) { try await items.next() }
    }

    @Test func forwardsClose() async throws {
        let items = generateMerged().makeAsyncIterator()
        await source.send(())
        try #require(try await items.next())
        source.finish()
        try #require(try await items.next() == nil)
        try await items.pollTask.value
    }

    @Test func closesOnDrop() async throws {
        let task: Task<Void, any Error>
        do {
            let items = generateMerged().makeAsyncIterator()
            task = items.pollTask
        }

        try await task.value
    }

    @Test func cancellationCanRaceWithUpstreamFinish() async throws {
        for _ in 0..<1_000 {
            let source = AsyncThrowingChannel<(), any Error>()
            let items = MergeItemSequence(inner: source).makeAsyncIterator()
            let next = Task { try await items.next() }

            await Task.yield()
            await withTaskGroup(of: Void.self) { group in
                group.addTask { source.finish() }
                group.addTask { next.cancel() }
            }

            _ = try? await next.value
            try? await items.pollTask.value
        }
    }
}

/// An upstream sequence a test drives: it sends items without waiting, and it reports every time
/// the sequence asks for one, so a test can wait until everything it sent has been handed over.
private final class ControlledSource: AsyncSequence, @unchecked Sendable {
    typealias Element = ()
    typealias AsyncIterator = Iterator

    private let stream: AsyncStream<Void>
    private let continuation: AsyncStream<Void>.Continuation
    private let pulls = Mutex(0)
    private let pullEvents = BroadcastStream<Int>()

    init() {
        var continuation: AsyncStream<Void>.Continuation?
        stream = AsyncStream { continuation = $0 }
        self.continuation = continuation!
    }

    /// Sends one item.
    func send() {
        continuation.yield(())
    }

    /// Ends the sequence.
    func finish() {
        continuation.finish()
    }

    /// Waits until the sequence has asked for its `count`-th item. It asks again only after it
    /// has handled the previous item, so by then everything sent before that is done.
    func waitForPulls(_ count: Int) async {
        // Subscribe first, so a pull that happens in between is not missed.
        let events = pullEvents.subscribe()
        if pulls.withLock({ $0 }) >= count {
            return
        }
        for await pulls in events where pulls >= count {
            return
        }
    }

    func makeAsyncIterator() -> Iterator {
        Iterator(source: self)
    }

    struct Iterator: AsyncIteratorProtocol {
        private let source: ControlledSource
        private var inner: AsyncStream<Void>.Iterator

        init(source: ControlledSource) {
            self.source = source
            self.inner = source.stream.makeAsyncIterator()
        }

        mutating func next() async -> Void? {
            let count = source.pulls.withLock { count in
                count += 1
                return count
            }
            source.pullEvents.dispatch(event: count)
            return await inner.next()
        }
    }
}
