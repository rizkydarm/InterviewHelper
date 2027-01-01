import Foundation

/// Single-consumer queue for transcript updates and their ordered control events.
@available(macOS 13.0, *)
public final class BoundedTranscriptQueue<Event: Sendable>: @unchecked Sendable {
    private struct Entry {
        let event: Event
        let previewID: UInt64?
    }

    private let lock = NSLock()
    private let capacity: Int
    private let wakeups: AsyncStream<Void>
    private let wakeup: AsyncStream<Void>.Continuation
    private var pending: [Entry] = []
    private var finished = false
    private var failure: (any Error)?

    public init(capacity: Int = 64) {
        precondition(capacity > 0)
        self.capacity = capacity
        (wakeups, wakeup) = AsyncStream.makeStream(bufferingPolicy: .bufferingNewest(1))
    }

    public var events: AsyncThrowingStream<Event, Error> {
        AsyncThrowingStream(unfolding: { try await self.next() })
    }

    /// Returns false if the producer must end the generation due to overflow.
    public func yield(_ event: Event, previewID: UInt64? = nil) -> Bool {
        lock.withLock {
            guard !finished else { return true }
            // Do not move a preview past an intervening final or control event.
            if let previewID, pending.last?.previewID == previewID {
                pending.removeLast()
            }
            guard pending.count < capacity else { return false }
            pending.append(Entry(event: event, previewID: previewID))
            wakeup.yield(())
            return true
        }
    }

    public func finish(throwing error: (any Error)? = nil, terminal: Event? = nil, keeping: (Event) -> Bool = { _ in false }) {
        lock.withLock {
            guard !finished else { return }
            if let terminal {
                pending = pending.filter { keeping($0.event) }
                if pending.count == capacity { pending.removeFirst() }
                pending.append(Entry(event: terminal, previewID: nil))
            }
            finished = true
            failure = error
            wakeup.finish()
        }
    }

    public func next() async throws -> Event? {
        var iterator = wakeups.makeAsyncIterator()
        while !Task.isCancelled {
            let (event, done, error): (Event?, Bool, (any Error)?) = lock.withLock {
                if !pending.isEmpty { return (pending.removeFirst().event, false, nil) }
                return (nil, finished, failure)
            }
            if let event { return event }
            if let error { throw error }
            if done { return nil }
            _ = await iterator.next()
        }
        return nil
    }
}
