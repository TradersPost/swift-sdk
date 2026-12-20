import Foundation

/// A stream of one endpoint: an `AsyncSequence` of `StreamEvent`s that keeps itself connected.
///
///     let stream = client.stream(.market, subscriptions: [.quotes(["AAPL"])])
///     for try await event in stream {
///         if case let .message(.quote(quote)) = event { print(quote.quote.symbol, quote.quote.last ?? "-") }
///     }
///
/// It opens a session for every connection (a ticket works once), connects, subscribes, pings, renews the session before it ends, and
/// reconnects with a back-off when the connection ends, subscribing again each time. The loop ends when the task that reads it is
/// cancelled, when `close()` is called, or when the stream fails for good (it then throws `TradersPostStreamError`). It is made to be
/// read by one task.
///
/// The market and the trading endpoint are independent sockets: make one stream for each you use.
public final class TradersPostStream: AsyncSequence, Sendable {
    public typealias Element = StreamEvent

    private let runner: StreamRunner
    private let started = Locked(false)
    private let task = Locked<Task<Void, Never>?>(nil)

    /// For a test, or for a session from somewhere else than the client: `sessions` answers a new session each time it is called.
    public init(
        endpoint: StreamEndpoint,
        subscriptions: [StreamSubscription],
        options: StreamOptions = StreamOptions(),
        sessions: @escaping @Sendable () async throws -> StreamingSession,
        transport: any StreamTransport,
        clock: any StreamClock = SystemStreamClock()
    ) {
        runner = StreamRunner(endpoint: endpoint, subscriptions: subscriptions, options: options, sessions: sessions, transport: transport, clock: clock)
    }

    deinit {
        runner.stop.raise()
        runner.queue.finish()
    }

    public var endpoint: StreamEndpoint { runner.endpoint }

    /// Subscribes to more: sent at once when connected, and again after every reconnect.
    public func add(_ subscription: StreamSubscription) async {
        await runner.add(subscription)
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
    /// A stream of one endpoint, with sessions opened by this client (a new one for every connection).
    ///
    /// - Parameters:
    ///   - endpoint: `.market` for quotes, `.trading` for orders and positions.
    ///   - subscriptions: What to receive. Sent after every `hello`.
    ///   - options: The timings and limits of the stream.
    ///   - transport: The WebSocket transport. Default: `URLSessionWebSocketTask` on Apple platforms. On Linux there is none in the core
    ///     package: use `NIOStreamTransport()` of the `TradersPostNIO` product.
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
            sessions: { [self] in try await streaming.open() },
            transport: transport ?? DefaultStreamTransport.make(),
            clock: clock
        )
    }
}

enum DefaultStreamTransport {
    static func make() -> any StreamTransport {
        #if canImport(Darwin)
        return URLSessionStreamTransport()
        #else
        return UnavailableStreamTransport()
        #endif
    }
}

/// The transport on a platform where the core package has none.
struct UnavailableStreamTransport: StreamTransport {
    func connect(_ request: StreamConnectRequest) async throws -> any StreamConnection {
        throw StreamTransportUnavailable("Streaming on this platform needs the TradersPostNIO product: add it to your target and pass transport: NIOStreamTransport() to client.stream.")
    }
}
