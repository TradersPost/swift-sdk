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
        case retry(cause: StreamDisconnect, wait: TimeInterval?, upFor: TimeInterval)
    }

    private struct Live {
        var lastSeen: Date
        var goodbyeAfterMs: Int?
        var goodbyeReason: String?
        var silent = false
        /// True while an event waits for the consumer to take it: nothing is read meanwhile, so that wait is no silence of the server.
        var delivering = false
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
    private let book: Locked<Book>
    private let gateway: StreamGateway?
    private let current = Locked<(any StreamConnection)?>(nil)
    private let commands = Locked<Int>(0)
    /// The 401 refusals in a row, since the last connection that reached `hello`: the first is retried with a new session (a ticket can
    /// be refused for a clock or a race and a new one is fine), the second ends the stream.
    private let unauthorized = Locked<Int>(0)
    /// A connection reached `hello`: from then on a token provider that fails is waited out.
    private let connected = Locked(false)
    /// What the attempt in progress failed with, for the reconnect notice.
    private let failure = Locked<(any Error)?>(nil)

    /// What the stream is subscribed to, and what this connection has been told and answered.
    private struct Book: Sendable {
        var entries: [(number: Int, subscription: StreamSubscription)] = []
        var next = 1
        /// True from the `hello` of this connection until it ends: commands may be sent.
        var ready = false
        /// What each subscription was when its `subscribe` was sent on this connection.
        var sent: [Int: StreamSubscription] = [:]
        /// The `subscription_id` the server gave each, on this connection.
        var serverIds: [Int: String] = [:]
        /// The subscriptions the server refused on this connection.
        var refused: Set<Int> = []
    }

    init(
        endpoint: StreamEndpoint,
        subscriptions: [StreamSubscription],
        options: StreamOptions,
        sessions: @escaping @Sendable () async throws -> StreamingSession,
        transport: any StreamTransport,
        clock: any StreamClock,
        gateway: StreamGateway? = nil
    ) {
        self.gateway = gateway
        self.endpoint = endpoint
        var book = Book()
        for subscription in subscriptions {
            book.entries.append((book.next, subscription))
            book.next += 1
        }
        self.book = Locked(book)
        self.options = options
        self.sessions = sessions
        self.transport = transport
        self.clock = clock
        self.queue = BoundedQueue(limit: options.queueLimit)
        self.decoder = JSONDecoder.forStream()
    }

    /// Adds a subscription: sent now when connected, and after every reconnect.
    func subscribe(_ subscription: StreamSubscription) async -> StreamSubscriptionHandle {
        let (number, live) = book.update { book -> (Int, Bool) in
            let number = book.next
            book.next += 1
            book.entries.append((number, subscription))

            if book.ready {
                book.sent[number] = subscription
            }

            return (number, book.ready)
        }

        if live, let connection = current.value {
            try? await connection.send(subscription.command(id: "s\(number)"))
        }

        return StreamSubscriptionHandle(number: number)
    }

    /// Stops a subscription: it is not sent again after a reconnect, and an `unsubscribe` is sent now when it is live.
    func unsubscribe(_ handle: StreamSubscriptionHandle) async {
        let serverId = book.update { book -> String? in
            book.entries.removeAll { $0.number == handle.number }
            book.sent[handle.number] = nil

            return book.serverIds.removeValue(forKey: handle.number)
        }

        // A subscription that is not answered yet is unsubscribed when its `subscribed` arrives.
        if let serverId, let connection = current.value {
            try? await connection.send(StreamCommand.unsubscribe(id: nextCommandId("u"), subscriptionId: serverId))
        }
    }

    /// Changes the symbols or the accounts of a subscription, now and for every reconnect.
    func update(_ handle: StreamSubscriptionHandle, change: StreamSubscriptionChange) async throws {
        enum Outcome { case unknown, invalid(String), done(serverId: String?, change: StreamSubscriptionChange) }

        let outcome = book.update { book -> Outcome in
            guard let index = book.entries.firstIndex(where: { $0.number == handle.number }) else {
                return .unknown
            }

            var subscription = book.entries[index].subscription

            if !change.addSymbols.isEmpty || !change.removeSymbols.isEmpty {
                guard subscription.channels.contains(.quotes) else {
                    return .invalid("Symbols can only be changed on a subscription to quotes.")
                }
            }

            if !change.addAccounts.isEmpty || !change.removeAccounts.isEmpty {
                guard case let .only(ids) = subscription.accounts else {
                    return .invalid("Accounts can only be changed on a subscription that names its accounts (.only), not on .all.")
                }

                var updated = ids.filter { !change.removeAccounts.contains($0) }
                updated.append(contentsOf: change.addAccounts.filter { !updated.contains($0) })

                guard !updated.isEmpty else {
                    return .invalid("A subscription keeps at least one account: use unsubscribe to drop the last.")
                }

                subscription.accounts = .only(updated)
            }

            var symbols = subscription.symbols.filter { !change.removeSymbols.contains($0) }
            symbols.append(contentsOf: change.addSymbols.filter { !symbols.contains($0) })
            subscription.symbols = symbols
            book.entries[index].subscription = subscription

            guard book.ready, let serverId = book.serverIds[handle.number] else {
                // Not live, or not answered yet: the answer to the `subscribe` brings it up to date.
                return .done(serverId: nil, change: change)
            }

            book.sent[handle.number] = subscription

            return .done(serverId: serverId, change: change)
        }

        switch outcome {
        case .unknown:
            throw TradersPostStreamError(kind: .invalidCommand, message: "This subscription is not on the stream (it was removed, or it belongs to another stream).")
        case let .invalid(message):
            throw TradersPostStreamError(kind: .invalidCommand, message: message)
        case let .done(serverId, change):
            if let serverId, let connection = current.value {
                try? await connection.send(StreamCommand.modify(id: nextCommandId("m"), subscriptionId: serverId, change: change))
            }
        }
    }

    /// Asks for fresh snapshots of the orders and positions of every live subscription (of one account when given). The number of
    /// `resync` commands sent: 0 when there is no live connection, where the snapshots come with the next subscribe anyway.
    func resync(account: String?) async throws -> Int {
        guard endpoint == .trading else {
            throw TradersPostStreamError(kind: .invalidCommand, message: "Only the trading stream has snapshots to resync: the market stream sends the next quote instead.")
        }

        let ids = book.update { book -> [String] in
            guard book.ready else { return [] }

            return book.entries
                .filter { $0.subscription.channels.contains(.orders) || $0.subscription.channels.contains(.positions) }
                .compactMap { book.serverIds[$0.number] }
        }

        guard let connection = current.value else { return 0 }

        var sent = 0

        for id in ids {
            do {
                try await connection.send(StreamCommand.resync(id: nextCommandId("x"), subscriptionId: id, account: account))
                sent += 1
            } catch {
                break
            }
        }

        return sent
    }

    /// One readable line for a transport failure: Foundation's own text and the code, not the dump of its `userInfo` (addresses, task objects).
    static func describe(_ error: any Error) -> String {
        let ns = error as NSError

        if ns.domain == NSURLErrorDomain || ns.domain == NSPOSIXErrorDomain || ns.domain == NSCocoaErrorDomain {
            return "\(ns.localizedDescription) (\(ns.domain) \(ns.code))"
        }

        return String(describing: error)
    }

    private func nextCommandId(_ prefix: String) -> String {
        "\(prefix)\(commands.update { value -> Int in value += 1; return value })"
    }

    func run() async {
        var attempt = 0

        while !stop.isRaised {
            failure.update { $0 = nil }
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
            case let .retry(cause, wait, upFor):
                // Only a connection that stayed up starts the back-off over: one that closes at once, with whatever code, does not.
                if upFor >= options.stableAfter {
                    attempt = 0
                }

                if let max = options.maxAttempts, attempt >= max {
                    queue.finish(TradersPostStreamError(kind: .gaveUp, message: "The stream gave up after \(attempt) failed attempts in a row."))
                    return
                }

                // What the server asked (`Retry-After`, a `goodbye`) can only make the wait longer than the back-off, and it is never sooner
                // than `minReconnectDelay`, even after a clean close, a `Retry-After: 0` or a back-off set to 0: no tight loop.
                let delay = max(options.minReconnectDelay, max(wait ?? 0, backoff(attempt)))
                attempt += 1

                do {
                    try await queue.push(.reconnecting(StreamReconnect(attempt: attempt, delay: delay, cause: cause, error: failure.value)))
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

    /// The longest a `Retry-After` is honored, so that an absurd value cannot park a stream for a day: an hour.
    private static let longestRetryAfter: TimeInterval = 3600

    private static let shortestRenewWait: TimeInterval = 10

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
            failure.update { $0 = error }

            return .retry(cause: .session(String(describing: error)), wait: nil, upFor: 0)
        }

        let selected = endpoint == .market ? session.endpoints.market : session.endpoints.trading

        guard let selected else {
            let reason = endpoint == .trading
                ? "the token lacks the stream:trading scope, or none of its accounts carries orders and positions (TradersPost Paper carries quotes only; a broker's own paper account streams orders, otherwise poll the REST API)"
                : "the token lacks the stream:market scope"

            return .fatal(TradersPostStreamError(kind: .noScope, message: "The session has no \(endpoint.rawValue) endpoint: \(reason)."))
        }

        guard var url = URL(string: selected.url) else {
            return .fatal(TradersPostStreamError(kind: .unavailable, message: "The session gave an address that is not a URL."))
        }

        if let gateway {
            guard let moved = gateway.apply(to: url) else {
                return .fatal(TradersPostStreamError(kind: .unavailable, message: "The session gave an address that is not a URL."))
            }

            url = moved
        }

        let request = StreamConnectRequest(url: url, subprotocol: session.subprotocol, ticket: selected.ticket)
        let connection: any StreamConnection

        do {
            guard let opened = try await race({ [transport] in try await transport.connect(request) }, stop: stop) else {
                return .stopped
            }
            connection = opened
        } catch let refused as StreamHandshakeFailure {
            // A refusal that repeating cannot change (the address or the credential is wrong) ends the stream: every 4xx but 408, 425 and 429,
            // and 5xx, pass. A 401 is the one exception: it passes once, with a new session, and a second one in a row ends the stream.
            if let status = refused.status, (400..<500).contains(status), ![408, 425, 429].contains(status) {
                if status == 401, unauthorized.update({ value -> Bool in value += 1; return value == 1 }) {
                    return .retry(cause: .refused(status: status), wait: refused.retryAfter.map { min($0, Self.longestRetryAfter) }, upFor: 0)
                }

                return .fatal(TradersPostStreamError(kind: .session, message: "The gateway refused the connection (HTTP \(status)): \(refused.message)"))
            }

            return .retry(cause: .refused(status: refused.status), wait: refused.retryAfter.map { min($0, Self.longestRetryAfter) }, upFor: 0)
        } catch let unavailable as StreamTransportUnavailable {
            return .fatal(TradersPostStreamError(kind: .unavailable, message: unavailable.message))
        } catch {
            return .retry(cause: .failed(Self.describe(error)), wait: nil, upFor: 0)
        }

        if let negotiated = connection.negotiatedSubprotocol, negotiated != session.subprotocol {
            await connection.close(code: 1002, reason: "subprotocol")

            return .fatal(TradersPostStreamError(kind: .unavailable, message: "The server did not speak \(session.subprotocol)."))
        }

        return await live(connection)
    }

    private func sessionFailure(_ error: TradersPostError) -> Cycle {
        failure.update { $0 = error }

        if error.fromTokenProvider, connected.value {
            return .retry(cause: .session(error.message), wait: nil, upFor: 0)
        }

        switch error.kind {
        case .rateLimited, .server, .connection, .timeout:
            return .retry(cause: .session(error.message), wait: error.retryAfter.map { min($0, Self.longestRetryAfter) }, upFor: 0)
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
        book.update { book in
            book.ready = false
            book.sent = [:]
            book.serverIds = [:]
            book.refused = []
        }
        current.update { $0 = connection }

        let heartbeat = Task { [clock, options] in
            while !Task.isCancelled {
                do {
                    try await clock.sleep(for: options.pingInterval)
                } catch {
                    return
                }

                let silent = state.update { live -> Bool in
                    live.silent = !live.delivering && clock.now.timeIntervalSince(live.lastSeen) > options.silenceTimeout

                    return live.silent
                }

                if silent {
                    over.raise()
                    return
                }

                do {
                    try await connection.send(StreamCommand.ping())
                } catch {
                    state.update { $0.failure = .failed("The ping could not be sent: \(Self.describe(error))") }
                    over.raise()
                    return
                }
            }
        }

        let renewal = Task { [self, clock, options, sessions, endpoint] in
            var number = 0

            for await expiresAt in renewals.stream {
                // `renewBefore` ahead of the end, but never sooner than half the time left or ten seconds from now: a session that
                // lasts less than `renewBefore` must not be renewed in a loop, one session request after the other.
                let left = expiresAt.timeIntervalSince(clock.now)

                do {
                    try await clock.sleep(for: max(left - options.renewBefore, left / 2, Self.shortestRenewWait))
                    number += 1

                    // A token provider that failed is asked again after the back-off. Any other failed renewal must not end the loop:
                    // the socket then ends with its session and the stream reconnects.
                    let next: StreamingSession
                    var failures = 0

                    while true {
                        do {
                            next = try await sessions()
                            break
                        } catch let error as TradersPostError where error.fromTokenProvider {
                            try await clock.sleep(for: max(options.minReconnectDelay, backoff(failures)))
                            failures += 1
                        }
                    }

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
                state.update { $0.failure = .failed(Self.describe(error)) }
                break readLoop
            }

            state.update { $0.lastSeen = clock.now }

            switch frame {
            case let .text(text):
                let message = StreamMessageParser.parse(text, decoder: decoder)

                switch message {
                case let .hello(value):
                    connected.update { $0 = true }
                    unauthorized.update { $0 = 0 }
                    renewals.continuation.yield(value.expiresAt)
                    await subscribeAll(on: connection)
                case let .subscribed(value):
                    await follow(value, on: connection)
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

                let refusal = refusalOf(message)

                if await deliver(.message(message), state: state) == false {
                    break readLoop
                }

                // Asked after the delivery, so that a subscribe the consumer has made by now counts.
                if let refusal, book.update({ book in book.entries.allSatisfy { book.refused.contains($0.number) } }) {
                    outcome = .fatal(refusal)
                }
            case let .binary(data):
                let raw = StreamMessageParser.unknown(type: nil, data: data, problem: "binary frame", decoder: decoder)

                if await deliver(.message(raw), state: state) == false {
                    break readLoop
                }
            case let .closed(code, reason):
                outcome = decide(code: code, reason: reason, state: state.value)
            }
        }

        // The connection is over: stop everything that belongs to it, and wait for it, so nothing outlives the stream.
        over.raise()
        book.update { $0.ready = false }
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
            return .retry(cause: .silence, wait: nil, upFor: upFor)
        }

        return .retry(cause: final.failure ?? .failed("The connection ended."), wait: nil, upFor: upFor)
    }

    private func withUptime(_ cycle: Cycle, _ upFor: TimeInterval) -> Cycle {
        if case let .retry(cause, wait, _) = cycle {
            return .retry(cause: cause, wait: wait, upFor: upFor)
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
                return .retry(cause: closed, wait: nil, upFor: 0)
            }

            return .fatal(TradersPostStreamError(kind: .replaced, message: "A newer connection replaced this one (4409).", closeCode: 4409))
        case 4401?, 4408?:
            // The session ended or the ticket was used: a new session fixes it, after the same back-off as any other close.
            return .retry(cause: closed, wait: nil, upFor: 0)
        default:
            if let ms = state.goodbyeAfterMs, ms > 0 {
                let seconds = Double(ms) / 1000

                return .retry(cause: closed, wait: seconds + options.random() * 1.5 * seconds, upFor: 0)
            }

            return .retry(cause: closed, wait: nil, upFor: 0)
        }
    }

    private func subscribeAll(on connection: any StreamConnection) async {
        let batch = book.update { book -> [(number: Int, subscription: StreamSubscription)] in
            book.ready = true
            let todo = book.entries.filter { book.sent[$0.number] == nil }

            for entry in todo {
                book.sent[entry.number] = entry.subscription
            }

            return todo
        }

        for entry in batch {
            try? await connection.send(entry.subscription.command(id: "s\(entry.number)"))
        }
    }

    /// The error that would end the stream for this message, when it refuses a `subscribe`: it is marked refused on this connection.
    private func refusalOf(_ message: StreamMessage) -> TradersPostStreamError? {
        guard case let .error(refused) = message, let id = refused.id, id.hasPrefix("s"), let number = Int(id.dropFirst()) else { return nil }

        let subscribing = book.update { book -> Bool in
            guard book.sent[number] != nil, book.serverIds[number] == nil else { return false }

            return book.refused.insert(number).inserted
        }

        guard subscribing else { return nil }

        return TradersPostStreamError(
            kind: .subscriptionRefused,
            message: "The server refused subscription \(number), and no other is left (\(refused.code): \(refused.message))",
            subscription: StreamSubscriptionHandle(number: number)
        )
    }

    /// The server answered a `subscribe`: remember its id for `unsubscribe`, `modify` and `resync`, and catch up with what changed
    /// (or was removed) while the answer was on its way.
    private func follow(_ answer: StreamSubscribed, on connection: any StreamConnection) async {
        guard answer.id.hasPrefix("s"), let number = Int(answer.id.dropFirst()) else { return }

        let commands = book.update { book -> [String] in
            guard let entry = book.entries.first(where: { $0.number == number }) else {
                return [StreamCommand.unsubscribe(id: nextCommandId("u"), subscriptionId: answer.subscriptionId)]
            }

            book.serverIds[number] = answer.subscriptionId

            guard let sent = book.sent[number], sent != entry.subscription else { return [] }

            book.sent[number] = entry.subscription

            var change = StreamSubscriptionChange()
            change.addSymbols = entry.subscription.symbols.filter { !sent.symbols.contains($0) }
            change.removeSymbols = sent.symbols.filter { !entry.subscription.symbols.contains($0) }

            if case let .only(now) = entry.subscription.accounts, case let .only(before) = sent.accounts {
                change.addAccounts = now.filter { !before.contains($0) }
                change.removeAccounts = before.filter { !now.contains($0) }
            }

            return [StreamCommand.modify(id: nextCommandId("m"), subscriptionId: answer.subscriptionId, change: change)]
        }

        for command in commands {
            try? await connection.send(command)
        }
    }

    /// Hands an event to the consumer, waiting when it is behind. False when the stream was stopped.
    private func deliver(_ event: StreamEvent, state: Locked<Live>) async -> Bool {
        state.update { $0.delivering = true }
        defer {
            state.update { live in
                live.delivering = false
                live.lastSeen = clock.now
            }
        }

        do {
            try await queue.push(event)

            return true
        } catch {
            return false
        }
    }
}
