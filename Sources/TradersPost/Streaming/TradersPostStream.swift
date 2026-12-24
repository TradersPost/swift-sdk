import Foundation

/// A stream of one endpoint: an `AsyncSequence` of `StreamEvent`s that keeps itself connected.
///
///     let stream = client.stream(.market, subscriptions: [.quotes(["AAPL"])])
///     for try await event in stream {
///         if case let .message(.quote(quote)) = event { print(quote.quote.symbol, quote.quote.last ?? "-") }
///     }
///
/// It opens a session for every connection (a ticket works once; the market and the trading stream of one client share one when they start together), connects, subscribes, pings, renews the session before it ends, and
/// reconnects with a back-off when the connection ends, subscribing again each time. The loop ends when the task that reads it is
/// cancelled, when `close()` is called, or when the stream fails for good (it then throws `TradersPostStreamError`). It is made to be
/// read by one task.
///
/// The market and the trading endpoint are independent sockets: make one stream for each you use.
public final class TradersPostStream: AsyncSequence, Sendable {
    public typealias Element = StreamEvent

    let runner: StreamRunner
    private let started = Locked(false)
    private let task = Locked<Task<Void, Never>?>(nil)

    /// For a test, or for a session from somewhere else than the client: `sessions` answers a new session each time it is called.
    public init(
        endpoint: StreamEndpoint,
        subscriptions: [StreamSubscription],
        options: StreamOptions = StreamOptions(),
        sessions: @escaping @Sendable () async throws -> StreamingSession,
        transport: any StreamTransport,
        clock: any StreamClock = SystemStreamClock(),
        gateway: StreamGateway? = nil
    ) {
        runner = StreamRunner(endpoint: endpoint, subscriptions: subscriptions, options: options, sessions: sessions, transport: transport, clock: clock, gateway: gateway)
    }

    deinit {
        runner.stop.raise()
        runner.queue.finish()
    }

    public var endpoint: StreamEndpoint { runner.endpoint }

    /// Subscribes to more on the live stream: sent when connected, as soon as its turn comes, and again after every reconnect. The handle names it for
    /// `update` and `unsubscribe`. (The subscriptions the stream was made with are numbered from 1, in order: `StreamSubscriptionHandle(number: 1)`
    /// is the first.) The call returns once the command is written, which can take a moment when many wait; cancelling the Task ends the
    /// wait, but the command is still sent. The same holds for `unsubscribe` and `update`.
    ///
    /// - Throws: `TradersPostStreamError` of kind `.invalidCommand` once the stream has ended.
    @discardableResult
    public func subscribe(_ subscription: StreamSubscription) async throws -> StreamSubscriptionHandle {
        try await runner.subscribe(subscription)
    }

    /// The same as `subscribe`.
    @discardableResult
    public func add(_ subscription: StreamSubscription) async throws -> StreamSubscriptionHandle {
        try await runner.subscribe(subscription)
    }

    /// Stops a subscription: an `unsubscribe` is sent now when it is live, and it is not sent again after a reconnect.
    public func unsubscribe(_ handle: StreamSubscriptionHandle) async {
        await runner.unsubscribe(handle)
    }

    /// Changes the symbols of a quotes subscription, or the accounts of a subscription that names its accounts, without losing its
    /// state (a `modify`): now when live, and in what is sent after a reconnect. Throws `TradersPostStreamError.invalidCommand` for a
    /// subscription that is not on this stream or a change that does not fit it (accounts of an `.all` subscription, symbols of
    /// orders, dropping the last account).
    public func update(_ handle: StreamSubscriptionHandle, _ change: StreamSubscriptionChange) async throws {
        try await runner.update(handle, change: change)
    }

    /// Asks for a fresh snapshot of the orders and positions of each live subscription, of one account when `account` is given, for
    /// example after a gap in `seq`. The snapshots arrive as `.message(.snapshot)` with `reason == .clientRequested`. Answers how many
    /// `resync` commands were sent: 0 when the stream is not connected (the next connection starts with snapshots anyway). The server
    /// refuses a second resync of an account within 5 seconds with an `error` message (`limit_exceeded`). Only on the trading stream:
    /// the market stream throws `TradersPostStreamError.invalidCommand`.
    @discardableResult
    public func resync(account: String? = nil) async throws -> Int {
        try await runner.resync(account: account)
    }

    /// Ends the stream and waits until its connection is closed and its tasks are done. Idempotent. The loop that reads it ends.
    public func close() async {
        runner.stop.raise()
        runner.queue.finish()

        let running = task.value

        await running?.value
    }

    public func makeAsyncIterator() -> Iterator {
        start()

        return Iterator(stream: self)
    }

    private func start() {
        let first = started.update { value -> Bool in
            defer { value = true }

            return !value
        }

        guard first else { return }

        let runner = runner
        task.update { $0 = Task { await runner.run() } }
    }

    public struct Iterator: AsyncIteratorProtocol {
        fileprivate let stream: TradersPostStream

        public mutating func next() async throws -> StreamEvent? {
            let runner = stream.runner

            return try await withTaskCancellationHandler {
                try await runner.queue.pop()
            } onCancel: {
                runner.stop.raise()
                runner.queue.finish()
            }
        }
    }
}

extension TradersPostClient {
    /// A stream of one endpoint, with sessions opened by this client: a new one for every connection, except that the market and the
    /// trading stream of this client share the session of whichever connects first when the other follows within 10 seconds (each
    /// takes its own ticket, once).
    ///
    /// - Parameters:
    ///   - endpoint: `.market` for quotes, `.trading` for orders and positions.
    ///   - subscriptions: What to receive. Sent after every `hello`.
    ///   - options: The timings and limits of the stream.
    ///   - transport: The WebSocket transport. Default: `URLSessionWebSocketTask` on Apple platforms and `NIOStreamTransport` (SwiftNIO)
    ///     on Linux, each trusting the client's `trustedCertificates`.
    ///   - clock: The clock, for tests.
    public func stream(
        _ endpoint: StreamEndpoint,
        subscriptions: [StreamSubscription],
        options: StreamOptions = StreamOptions(),
        transport: (any StreamTransport)? = nil,
        clock: any StreamClock = SystemStreamClock()
    ) -> TradersPostStream {
        TradersPostStream(
            endpoint: endpoint,
            subscriptions: subscriptions,
            options: options,
            // The stream keeps its client: the pool does not, and a stream whose client was released could never get a session.
            sessions: { [client = self, pool = streamSessionPool, clock] in
                _ = client

                return try await pool.session(for: endpoint, clock: clock)
            },
            transport: transport ?? DefaultStreamTransport.make(trustedCertificates: trustedCertificates),
            clock: clock,
            gateway: streamGateway
        )
    }
}

extension TradersPostClient {
    /// The pool of this client. The client class is generated and has no room for it, so the pools live here, one for each client; an entry
    /// keeps its client weakly and goes when the client does.
    var streamSessionPool: StreamSessionPool {
        StreamSessionPools.shared.pool(for: self)
    }
}

private final class StreamSessionPools: @unchecked Sendable {
    static let shared = StreamSessionPools()

    private struct Entry {
        weak var client: TradersPostClient?
        let pool: StreamSessionPool
    }

    private let lock = NSLock()
    private var entries: [ObjectIdentifier: Entry] = [:]

    func pool(for client: TradersPostClient) -> StreamSessionPool {
        lock.lock()
        defer { lock.unlock() }

        entries = entries.filter { $0.value.client != nil }

        if let entry = entries[ObjectIdentifier(client)], entry.client === client {
            return entry.pool
        }

        // The pool must not keep the client alive: it asks for the session through a weak reference.
        let pool = StreamSessionPool { [weak client] in
            guard let client else { throw TradersPostError(kind: .connection, status: nil, code: nil, message: "The client was released.") }

            return try await client.streaming.open()
        }
        entries[ObjectIdentifier(client)] = Entry(client: client, pool: pool)

        return pool
    }
}

enum DefaultStreamTransport {
    static func make(trustedCertificates: TrustedCertificates? = nil) -> any StreamTransport {
        #if canImport(Darwin)
        return URLSessionStreamTransport(trustedCertificates: trustedCertificates)
        #elseif os(Linux)
        return NIOStreamTransport(trustedCertificates: trustedCertificates)
        #else
        return UnavailableStreamTransport()
        #endif
    }
}

/// The transport on a platform with neither `URLSessionWebSocketTask` nor SwiftNIO.
struct UnavailableStreamTransport: StreamTransport {
    func connect(_ request: StreamConnectRequest) async throws -> any StreamConnection {
        throw StreamTransportUnavailable("This platform has no WebSocket transport: pass your own StreamTransport to client.stream.")
    }
}
