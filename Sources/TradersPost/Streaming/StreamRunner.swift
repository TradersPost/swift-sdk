import Foundation

/// A value several tasks read and change.
final class Locked<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Value

    init(_ value: Value) {
        stored = value
    }

    var value: Value {
        lock.lock()
        defer { lock.unlock() }

        return stored
    }

    @discardableResult
    func update<Result>(_ change: (inout Value) -> Result) -> Result {
        lock.lock()
        defer { lock.unlock() }

        return change(&stored)
    }
}

/// Runs one endpoint for good: opens a session, connects with its ticket, subscribes, keeps the connection alive and renewed, and
/// connects again (with a new session each time) when it ends, until it is stopped or fails for a reason retrying cannot fix.
final class StreamRunner: Sendable {
    private enum Cycle {
        case stopped
        case fatal(TradersPostStreamError)
        case idle(String?)
        case retry(cause: StreamDisconnect, wait: TimeInterval?, upFor: TimeInterval, resetBackoff: Bool)
    }

    private struct Live {
        var lastSeen: Date
        var goodbyeAfterMs: Int?
        var goodbyeReason: String?
        var silent = false
        var failure: StreamDisconnect?
    }

    let endpoint: StreamEndpoint
    let queue: BoundedQueue<StreamEvent>
    let stop = Latch()

    private let sessions: @Sendable () async throws -> StreamingSession
    private let transport: any StreamTransport
    private let clock: any StreamClock
    private let options: StreamOptions
    private let decoder: JSONDecoder
    private let subscriptions: Locked<[StreamSubscription]>
    private let current = Locked<(any StreamConnection)?>(nil)
    private let commands = Locked<Int>(0)

    init(
        endpoint: StreamEndpoint,
        subscriptions: [StreamSubscription],
        options: StreamOptions,
        sessions: @escaping @Sendable () async throws -> StreamingSession,
        transport: any StreamTransport,
        clock: any StreamClock
    ) {
        self.endpoint = endpoint
        self.subscriptions = Locked(subscriptions)
        self.options = options
        self.sessions = sessions
        self.transport = transport
        self.clock = clock
        self.queue = BoundedQueue(limit: options.queueLimit)
        self.decoder = CodableHelper().jsonDecoder
    }

    /// Adds a subscription: sent now when connected, and after every reconnect.
    func add(_ subscription: StreamSubscription) async {
        let number = subscriptions.update { list -> Int in
            list.append(subscription)
            return list.count
        }

        if let connection = current.value {
            try? await connection.send(subscription.command(id: "s\(number)"))
        }
    }

    func run() async {
        var attempt = 0

        while !stop.isRaised {
            let outcome = await cycle()

            switch outcome {
            case .stopped:
                queue.finish()
                return
            case let .fatal(error):
                queue.finish(error)
                return
            case let .idle(reason):
                try? await queue.push(.ended(.idle(reason: reason)))
                queue.finish()
                return
            case let .retry(cause, wait, upFor, resetBackoff):
                if resetBackoff || upFor >= options.stableAfter {
                    attempt = 0
                }

                if let max = options.maxAttempts, attempt >= max {
                    queue.finish(TradersPostStreamError(kind: .gaveUp, message: "The stream gave up after \(attempt) failed attempts in a row."))
                    return
                }

                let delay = wait ?? backoff(attempt)
                attempt += 1

                do {
                    try await queue.push(.reconnecting(StreamReconnect(attempt: attempt, delay: delay, cause: cause)))
                } catch {
                    return
                }

                do {
                    // The wait ends at once when the stream is stopped, and a wait that fails (cancelled) ends the stream.
                    guard try await race({ [clock] in try await clock.sleep(for: delay) }, stop: stop) != nil else {
                        queue.finish()
                        return
                    }
                } catch {
                    queue.finish()
                    return
                }
            }
        }

        queue.finish()
    }

    private func backoff(_ attempt: Int) -> TimeInterval {
        min(options.maxBackoff, options.firstBackoff * pow(2, Double(min(attempt, 30)))) + options.random() * options.jitter
    }

    // MARK: one connection

    private func cycle() async -> Cycle {
        let session: StreamingSession

        do {
            guard let opened = try await race({ [sessions] in try await sessions() }, stop: stop) else {
                return .stopped
            }
            session = opened
        } catch let error as TradersPostError {
            return sessionFailure(error)
        } catch {
            return .retry(cause: .session(String(describing: error)), wait: nil, upFor: 0, resetBackoff: false)
        }

        let selected = endpoint == .market ? session.endpoints.market : session.endpoints.trading

        guard let selected else {
            return .fatal(TradersPostStreamError(kind: .noScope, message: "The token has no scope for the \(endpoint.rawValue) endpoint (stream:\(endpoint.rawValue))."))
        }

        guard let url = URL(string: selected.url) else {
            return .fatal(TradersPostStreamError(kind: .unavailable, message: "The session gave an address that is not a URL."))
        }

        let request = StreamConnectRequest(url: url, subprotocol: session.subprotocol, ticket: selected.ticket)
        let connection: any StreamConnection

        do {
            guard let opened = try await race({ [transport] in try await transport.connect(request) }, stop: stop) else {
                return .stopped
            }
            connection = opened
        } catch let refused as StreamHandshakeFailure {
            return .retry(cause: .refused(status: refused.status), wait: refused.retryAfter.map { min($0, 30) }, upFor: 0, resetBackoff: false)
        } catch let unavailable as StreamTransportUnavailable {
            return .fatal(TradersPostStreamError(kind: .unavailable, message: unavailable.message))
        } catch {
            return .retry(cause: .failed(String(describing: error)), wait: nil, upFor: 0, resetBackoff: false)
        }

        if let negotiated = connection.negotiatedSubprotocol, negotiated != session.subprotocol {
            await connection.close(code: 1002, reason: "subprotocol")

            return .fatal(TradersPostStreamError(kind: .unavailable, message: "The server did not speak \(session.subprotocol)."))
        }

        return await live(connection)
    }

    private func sessionFailure(_ error: TradersPostError) -> Cycle {
        switch error.kind {
        case .rateLimited, .server, .connection:
            return .retry(cause: .session(error.message), wait: error.retryAfter.map { min($0, 30) }, upFor: 0, resetBackoff: false)
        default:
            return .fatal(TradersPostStreamError(kind: .session, message: "A streaming session could not be opened: \(error.message)", underlying: error))
        }
    }

    private func live(_ connection: any StreamConnection) async -> Cycle {
        let startedAt = clock.now
        let state = Locked(Live(lastSeen: startedAt))
        let over = Latch()
        let renewals = AsyncStream<Date>.makeStream()

        stop.onRaise { over.raise() }
        current.update { $0 = connection }

        let heartbeat = Task { [clock, options] in
            while !Task.isCancelled {
                do {
                    try await clock.sleep(for: options.pingInterval)
                } catch {
                    return
                }

                if clock.now.timeIntervalSince(state.value.lastSeen) > options.silenceTimeout {
                    state.update { $0.silent = true }
                    over.raise()
                    return
                }

                do {
                    try await connection.send(StreamCommand.ping())
                } catch {
                    state.update { $0.failure = .failed("The ping could not be sent: \(error)") }
                    over.raise()
                    return
                }
            }
        }

        let renewal = Task { [clock, options, sessions, endpoint] in
            var number = 0

            for await expiresAt in renewals.stream {
                let wait = expiresAt.timeIntervalSince(clock.now) - options.renewBefore

                do {
                    try await clock.sleep(for: max(0, wait))
                    number += 1

                    // A failed renewal must not end the loop: the socket then ends with its session and the stream reconnects.
                    let next = try await sessions()
                    let ticket = endpoint == .market ? next.endpoints.market?.ticket : next.endpoints.trading?.ticket

                    if let ticket {
                        try await connection.send(StreamCommand.reauthorize(id: "r\(number)", ticket: ticket))
                    }
                } catch is CancellationError {
                    return
                } catch {
                    continue
                }
            }
        }

        var outcome: Cycle?

        readLoop: while outcome == nil {
            let frame: StreamFrame

            do {
                guard let received = try await race({ try await connection.receive() }, stop: over) else {
                    break readLoop
                }
                frame = received
            } catch {
                state.update { $0.failure = .failed(String(describing: error)) }
                break readLoop
            }

            state.update { $0.lastSeen = clock.now }

            switch frame {
            case let .text(text):
                let message = StreamMessageParser.parse(text, decoder: decoder)

                switch message {
                case let .hello(value):
                    renewals.continuation.yield(value.expiresAt)
                    await subscribeAll(on: connection)
                case let .reauthorized(value):
                    renewals.continuation.yield(value.expiresAt)
                case let .goodbye(value):
                    state.update {
                        $0.goodbyeAfterMs = value.reconnectAfterMs
                        $0.goodbyeReason = value.reason
                    }
                case .pong:
                    continue readLoop
                default:
                    break
                }

                if await deliver(.message(message)) == false {
                    break readLoop
                }
            case let .binary(data):
                let raw = StreamMessageParser.unknown(type: nil, data: data, problem: "binary frame", decoder: decoder)

                if await deliver(.message(raw)) == false {
                    break readLoop
                }
            case let .closed(code, reason):
                outcome = decide(code: code, reason: reason, state: state.value)
            }
        }

        // The connection is over: stop everything that belongs to it, and wait for it, so nothing outlives the stream.
        over.raise()
        current.update { $0 = nil }
        heartbeat.cancel()
        renewal.cancel()
        renewals.continuation.finish()
        await connection.close(code: 1000, reason: "")
        await heartbeat.value
        await renewal.value

        let upFor = clock.now.timeIntervalSince(startedAt)

        if let outcome {
            return withUptime(outcome, upFor)
        }

        if stop.isRaised {
            return .stopped
        }

        let final = state.value

        if final.silent {
            return .retry(cause: .silence, wait: nil, upFor: upFor, resetBackoff: false)
        }

        return .retry(cause: final.failure ?? .failed("The connection ended."), wait: nil, upFor: upFor, resetBackoff: false)
    }

    private func withUptime(_ cycle: Cycle, _ upFor: TimeInterval) -> Cycle {
        if case let .retry(cause, wait, _, reset) = cycle {
            return .retry(cause: cause, wait: wait, upFor: upFor, resetBackoff: reset)
        }

        return cycle
    }

    /// What a close code means: stop, fail, or connect again (and how soon).
    private func decide(code: Int?, reason: String?, state: Live) -> Cycle {
        let closed = StreamDisconnect.closed(code: code, reason: reason)
        let said = reason.map { $0.isEmpty ? "" : ": " + $0 } ?? ""

        switch code {
        case 4403?:
            return .fatal(TradersPostStreamError(kind: .accessRemoved, message: "Access to the \(endpoint.rawValue) stream was removed (4403)\(said)", closeCode: 4403))
        case 4400?:
            return .fatal(TradersPostStreamError(kind: .protocolError, message: "The server refused a frame of this client (4400)\(said)", closeCode: 4400))
        case 4410?:
            return .idle(state.goodbyeReason ?? reason)
        case 4409?:
            if options.reconnectWhenReplaced {
                return .retry(cause: closed, wait: nil, upFor: 0, resetBackoff: false)
            }

            return .fatal(TradersPostStreamError(kind: .replaced, message: "A newer connection replaced this one (4409).", closeCode: 4409))
        case 4401?, 4408?:
            // The session ended or the ticket was used: a new session fixes it, so the back-off starts over.
            return .retry(cause: closed, wait: nil, upFor: 0, resetBackoff: true)
        default:
            if let ms = state.goodbyeAfterMs, ms > 0 {
                let seconds = Double(ms) / 1000

                return .retry(cause: closed, wait: seconds + options.random() * 1.5 * seconds, upFor: 0, resetBackoff: false)
            }

            return .retry(cause: closed, wait: nil, upFor: 0, resetBackoff: false)
        }
    }

    private func subscribeAll(on connection: any StreamConnection) async {
        for (index, subscription) in subscriptions.value.enumerated() {
            try? await connection.send(subscription.command(id: "s\(index + 1)"))
        }
    }

    /// Hands an event to the consumer, waiting when it is behind. False when the stream was stopped.
    private func deliver(_ event: StreamEvent) async -> Bool {
        do {
            try await queue.push(event)

            return true
        } catch {
            return false
        }
    }
}
