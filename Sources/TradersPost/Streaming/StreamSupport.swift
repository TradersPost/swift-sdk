import Foundation

/// The events a stream holds for a consumer that is slower than the server: a FIFO queue of a fixed size. When it is full the
/// producer waits (`push` suspends), so the reading from the socket stops and the socket's own buffers fill: nothing is dropped, and a
/// consumer that does not catch up is closed by the server (`4509`), after which the stream reconnects and recovers from snapshots.
final class BoundedQueue<Element: Sendable>: @unchecked Sendable {
    struct Ended: Error {}

    private enum Take {
        case element(Element)
        case empty
        case finished((any Error)?)
    }

    private let lock = NSLock()
    private let limit: Int
    private var items: [Element] = []
    private var finished = false
    private var failure: (any Error)?
    private var consumers: [CheckedContinuation<Void, Never>] = []
    private var producers: [CheckedContinuation<Void, any Error>] = []

    init(limit: Int) {
        self.limit = max(1, limit)
    }

    /// An element waits for room: the consumer is behind.
    var isHoldingAProducer: Bool {
        lock.lock()
        defer { lock.unlock() }

        return !producers.isEmpty
    }

    /// Adds an element, waiting for room. Throws `Ended` once the queue is finished.
    func push(_ element: Element) async throws {
        while true {
            let (added, consumer) = tryPush(element)

            consumer?.resume()

            if added == true {
                return
            }

            if added == nil {
                throw Ended()
            }

            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                waitForRoom(continuation)
            }
        }
    }

    /// The next element; nil when the queue finished without a failure. Throws the failure it finished with once it is empty.
    func pop() async throws -> Element? {
        while true {
            let (taken, producer) = take()

            producer?.resume()

            switch taken {
            case let .element(element):
                return element
            case let .finished(error):
                if let error {
                    throw error
                }
                return nil
            case .empty:
                await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                    waitForElement(continuation)
                }
            }
        }
    }

    /// Ends the queue: what is held is still delivered, then `pop` answers nil (or throws `failure`). Wakes everyone who waits.
    func finish(_ failure: (any Error)? = nil) {
        lock.lock()
        if !finished {
            finished = true
            self.failure = failure
        }
        let waitingConsumers = consumers
        let waitingProducers = producers
        consumers = []
        producers = []
        lock.unlock()

        waitingConsumers.forEach { $0.resume() }
        waitingProducers.forEach { $0.resume(throwing: Ended()) }
    }

    /// Ends the queue and drops what is held.
    func abandon(_ failure: (any Error)? = nil) {
        lock.lock()
        items = []
        lock.unlock()
        finish(failure)
    }

    private func tryPush(_ element: Element) -> (Bool?, CheckedContinuation<Void, Never>?) {
        lock.lock()
        defer { lock.unlock() }

        if finished {
            return (nil, nil)
        }

        guard items.count < limit else {
            return (false, nil)
        }

        items.append(element)

        return (true, consumers.isEmpty ? nil : consumers.removeFirst())
    }

    private func take() -> (Take, CheckedContinuation<Void, any Error>?) {
        lock.lock()
        defer { lock.unlock() }

        if !items.isEmpty {
            return (.element(items.removeFirst()), producers.isEmpty ? nil : producers.removeFirst())
        }

        return (finished ? .finished(failure) : .empty, nil)
    }

    private func waitForRoom(_ continuation: CheckedContinuation<Void, any Error>) {
        lock.lock()

        if finished {
            lock.unlock()
            continuation.resume(throwing: Ended())
        } else if items.count < limit {
            lock.unlock()
            continuation.resume()
        } else {
            producers.append(continuation)
            lock.unlock()
        }
    }

    private func waitForElement(_ continuation: CheckedContinuation<Void, Never>) {
        lock.lock()

        if finished || !items.isEmpty {
            lock.unlock()
            continuation.resume()
        } else {
            consumers.append(continuation)
            lock.unlock()
        }
    }
}

/// A flag that is raised once, and tells everyone who waits for it or asked to be told.
final class Latch: @unchecked Sendable {
    private let lock = NSLock()
    private var raisedAlready = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private var callbacks: [Int: @Sendable () -> Void] = [:]
    private var next = 0

    /// How many callbacks wait to be told: a test that a caller which asks and stops waiting does not leave its callback behind.
    var pendingCallbacks: Int {
        lock.lock()
        defer { lock.unlock() }

        return callbacks.count
    }

    var isRaised: Bool {
        lock.lock()
        defer { lock.unlock() }

        return raisedAlready
    }

    func raise() {
        lock.lock()
        if raisedAlready {
            lock.unlock()
            return
        }
        raisedAlready = true
        let waiting = waiters
        let told = callbacks.values
        waiters = []
        callbacks = [:]
        lock.unlock()

        waiting.forEach { $0.resume() }
        told.forEach { $0() }
    }

    func wait() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            lock.lock()
            if raisedAlready {
                lock.unlock()
                continuation.resume()
            } else {
                waiters.append(continuation)
                lock.unlock()
            }
        }
    }

    /// Tells `callback` once the latch is raised, at once if it is. Returns what `forget` takes to stop waiting to tell it.
    @discardableResult
    func onRaise(_ callback: @escaping @Sendable () -> Void) -> Int {
        lock.lock()
        if raisedAlready {
            lock.unlock()
            callback()

            return -1
        }

        let id = next
        next += 1
        callbacks[id] = callback
        lock.unlock()

        return id
    }

    /// The callback of `onRaise` is not wanted any more: without this, one that is asked for on every frame of a connection would
    /// stay, and with it everything it holds, until the connection ends.
    func forget(_ id: Int) {
        lock.lock()
        callbacks[id] = nil
        lock.unlock()
    }
}

/// Waits for `operation` or for `stop`, whichever comes first, and does not wait for `operation` once `stop` is raised: its task is
/// cancelled and left to finish by itself. That is what makes closing a connection not depend on whether its pending `receive()` is
/// woken by the close, which differs between WebSocket libraries. Returns nil when `stop` came first.
func race<Value: Sendable>(_ operation: @escaping @Sendable () async throws -> Value, stop: Latch) async throws -> Value? {
    let box = RaceBox<Value>()
    let task = Task { box.finish(await Result { try await operation() }) }

    let registration = stop.onRaise { box.finish(nil) }

    defer { stop.forget(registration) }

    let outcome = await withTaskCancellationHandler {
        await box.wait()
    } onCancel: {
        box.finish(nil)
    }

    task.cancel()

    guard let outcome else {
        return nil
    }

    return try outcome.get()
}

private final class RaceBox<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var outcome: Result<Value, any Error>?
    private var done = false
    private var waiter: CheckedContinuation<Result<Value, any Error>?, Never>?

    func finish(_ result: Result<Value, any Error>?) {
        lock.lock()
        if done {
            lock.unlock()
            return
        }
        done = true
        outcome = result
        let waiting = waiter
        waiter = nil
        lock.unlock()

        waiting?.resume(returning: result)
    }

    func wait() async -> Result<Value, any Error>? {
        await withCheckedContinuation { (continuation: CheckedContinuation<Result<Value, any Error>?, Never>) in
            lock.lock()
            if done {
                let result = outcome
                lock.unlock()
                continuation.resume(returning: result)
            } else {
                waiter = continuation
                lock.unlock()
            }
        }
    }
}

extension Result where Failure == any Error {
    /// The outcome of an async throwing call.
    init(catching body: () async throws -> Success) async {
        do {
            self = .success(try await body())
        } catch {
            self = .failure(error)
        }
    }
}
