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
        case idle(reason: String?, cause: StreamDisconnect, upFor: TimeInterval)
        case retry(cause: StreamDisconnect, wait: TimeInterval?, upFor: TimeInterval)
    }

    private struct Live {
        var lastSeen: Date
        /// When the server's `hello` arrived: how long a connection was up is counted from it.
        var helloAt: Date?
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
    private let current = Locked<CommandLink?>(nil)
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
        /// The `modify` commands of this connection that are not answered, by command id: what takes each one back.
        var modifies: [String: (number: Int, undo: StreamSubscriptionChange)] = [:]
        /// The subscriptions narrowed while their `subscribe` of this connection was not answered.
        var narrowed: Set<Int> = []
        /// The subscriptions that were sent on an earlier connection: a `hello` narrows these.
        var everSent: Set<Int> = []
        /// The accounts a `hello` or `access.changed` of this endpoint has listed, and the modes each may be streamed in now.
        var listed: Set<String> = []
        var modes: [String: Set<TradingMode>] = [:]
        /// The quotes subscriptions whose last symbol was removed: no `subscribe` is sent for one until it has a symbol again.
        var emptied: Set<Int> = []
        /// What this connection's `hello` left with nothing: sent unchanged, so that the refusal tells the caller, and then dropped.
        var doomed: Set<Int> = []
        /// True once the stream is over: `subscribe` is refused from then on.
        var ended = false

        /// Puts `subscription` in the place of the one numbered `number`.
        mutating func replace(_ number: Int, with subscription: StreamSubscription) {
            guard let index = entries.firstIndex(where: { $0.number == number }) else { return }

            if subscription.isEmptyQuotes, !entries[index].subscription.isEmptyQuotes {
                emptied.insert(number)
            } else if !subscription.isEmptyQuotes {
                emptied.remove(number)
            }

            entries[index].subscription = subscription
        }

        mutating func list(_ accounts: [StreamHelloAccount]) {
            for account in accounts {
                listed.insert(account.connectionAccountId)
                modes[account.connectionAccountId, default: []].insert(account.mode)
            }
        }

        /// Stops holding a subscription. What was `sent` of it stays, so that a refusal of it is still told.
        mutating func drop(_ number: Int) {
            entries.removeAll { $0.number == number }
            serverIds[number] = nil
            emptied.remove(number)
        }

        /// The accounts an `access.changed` removed are taken out of what was sent: the gateway has narrowed it, and the replay asks for
        /// the same. One that comes back is not put back: the gateway does not widen a subscription it narrowed.
        mutating func changeAccess(_ change: StreamAccessChanged) {
            list(change.added)

            for removed in change.removed {
                modes[removed.connectionAccountId]?.remove(removed.mode)
            }

            let gone = Set(change.removed.map(\.connectionAccountId).filter { modes[$0]?.isEmpty ?? true })

            for (number, asked) in sent {
                guard let entry = entries.first(where: { $0.number == number }) else { continue }

                switch entry.subscription.losing(gone) {
                case .none:
                    continue
                case let .narrowed(left):
                    replace(number, with: left)

                    if case let .narrowed(leftOfSent) = asked.losing(gone) {
                        sent[number] = leftOfSent
                    }

                    if serverIds[number] == nil { narrowed.insert(number) }
                case .everything:
                    drop(number)
                    sent[number] = nil
                }
            }

            // What still waits for its turn is narrowed too.
            for entry in entries where sent[entry.number] == nil {
                switch entry.subscription.losing(gone) {
                case .none: continue
                case let .narrowed(left): replace(entry.number, with: left)
                case .everything: drop(entry.number)
                }
            }
        }

        /// What a `hello` no longer lists was removed while disconnected. Answers the subscriptions this leaves with nothing: they are
        /// sent unchanged, so that the refusal tells the caller, and then dropped.
        mutating func greet(_ accounts: [StreamHelloAccount]) -> [Int] {
            let now = Set(accounts.map(\.connectionAccountId))
            let gone = listed.subtracting(now)
            modes = [:]
            list(accounts)
            var doomed: [Int] = []

            for entry in entries where everSent.contains(entry.number) {
                switch entry.subscription.losing(gone) {
                case .none: continue
                case let .narrowed(left): replace(entry.number, with: left)
                case .everything: doomed.append(entry.number)
                }
            }

            return doomed
        }

        /// The server answered the `modify` with this command id: a refused one is taken back, or a reconnect would ask for it
        /// again in a `subscribe`, whose refusal ends the stream.
        mutating func settle(_ id: String, refused: Bool) {
            guard let pending = modifies.removeValue(forKey: id), refused,
                  let entry = entries.first(where: { $0.number == pending.number })
            else { return }

            var restored = entry.subscription.applying(pending.undo)

            // Taking it back never brings back an account that was removed.
            switch restored.losing(listed.filter { modes[$0]?.isEmpty ?? true }) {
            case .none: break
            case let .narrowed(left): restored = left
            case .everything: return
            }

            replace(pending.number, with: restored)
            sent[pending.number] = restored
        }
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
    func subscribe(_ subscription: StreamSubscription) async throws -> StreamSubscriptionHandle {
        guard !subscription.isEmptyQuotes else {
            throw StreamSubscription.emptyQuotes
        }

        let added = book.update { book -> (Int, Bool)? in
            if book.ended || stop.isRaised {
                return nil
            }

            let number = book.next
            book.next += 1
            book.entries.append((number, subscription))

            return (number, book.ready)
        }

        guard let (number, live) = added else {
            throw TradersPostStreamError(kind: .invalidCommand, message: "The stream has ended: make a new one with client.stream.")
        }

        if live, let link = current.value {
            await link.send(subscribeCommand(number))
        }

        return StreamSubscriptionHandle(number: number)
    }

    /// Stops a subscription: it is not sent again after a reconnect, and an `unsubscribe` is sent now when it is live.
    func unsubscribe(_ handle: StreamSubscriptionHandle) async {
        let serverId = book.update { book -> String? in
            book.entries.removeAll { $0.number == handle.number }
            book.sent[handle.number] = nil
            book.emptied.remove(handle.number)

            return book.serverIds[handle.number]
        }

        // One that was never written needs no command, and one not answered yet is unsubscribed when its `subscribed` arrives. The
        // server's id of it is forgotten only once the `unsubscribe` is written.
        if let serverId, let link = current.value {
            let command = StreamCommand.unsubscribe(id: nextCommandId("u"), subscriptionId: serverId)

            if await link.send({ command }) {
                book.update { $0.serverIds[handle.number] = nil }
            }
        }
    }

    /// Changes the symbols or the accounts of a subscription, now and for every reconnect.
    func update(_ handle: StreamSubscriptionHandle, change: StreamSubscriptionChange) async throws {
        enum Outcome { case unknown, invalid(String), modify(CommandLink, AsyncStream<Bool>), subscribe, later }

        var normalized = change
        normalized.addAccounts = change.addAccounts.map(StreamAccounts.canonical)
        normalized.removeAccounts = change.removeAccounts.map(StreamAccounts.canonical)
        let change = normalized

        let outcome = book.update { book -> Outcome in
            guard let index = book.entries.firstIndex(where: { $0.number == handle.number }) else {
                return .unknown
            }

            let before = book.entries[index].subscription

            if !change.addSymbols.isEmpty || !change.removeSymbols.isEmpty {
                guard before.channels.contains(.quotes) else {
                    return .invalid("Symbols can only be changed on a subscription to quotes.")
                }
            }

            if !change.addAccounts.isEmpty || !change.removeAccounts.isEmpty {
                guard case let .only(ids) = before.accounts else {
                    return .invalid("Accounts can only be changed on a subscription that names its accounts (.only), not on .all.")
                }

                guard !change.addAccounts.isEmpty || ids.contains(where: { !change.removeAccounts.contains($0) }) else {
                    return .invalid("A subscription keeps at least one account: use unsubscribe to drop the last.")
                }
            }

            let subscription = before.applying(change)
            book.replace(handle.number, with: subscription)

            guard book.ready else { return .later }

            // Refused on this connection: it is asked for again as it is now, and a second refusal counts as the first one did.
            if book.refused.remove(handle.number) != nil { book.sent[handle.number] = nil }

            // Not written yet (it waits for its turn, or had no symbol): the `subscribe` says what it is when it goes.
            if book.sent[handle.number] == nil {
                return book.emptied.contains(handle.number) ? .later : .subscribe
            }

            // Not answered yet: the answer to the `subscribe` brings it up to date.
            guard let serverId = book.serverIds[handle.number] else { return .later }

            book.sent[handle.number] = subscription
            let id = nextCommandId("m")
            book.modifies[id] = (handle.number, subscription.changes(to: before))

            guard let link = current.value else { return .later }

            let command = StreamCommand.modify(id: id, subscriptionId: serverId, change: change)

            // Queued before the lock is let go: two changes made at once are written in the order they were recorded.
            return .modify(link, link.post { command })
        }

        switch outcome {
        case .unknown:
            throw TradersPostStreamError(kind: .invalidCommand, message: "This subscription is not on the stream (it was removed, or it belongs to another stream).")
        case let .invalid(message):
            throw TradersPostStreamError(kind: .invalidCommand, message: message)
        case let .modify(link, written):
            _ = await link.written(written)
        case .subscribe:
            await current.value?.send(subscribeCommand(handle.number))
        case .later:
            break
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

        guard let link = current.value else { return 0 }

        let account = account.map(StreamAccounts.canonical)
        var sent = 0

        for id in ids {
            let command = StreamCommand.resync(id: nextCommandId("x"), subscriptionId: id, account: account)

            guard await link.send({ command }) else { break }

            sent += 1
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

        // A ping every 0 seconds is a loop with no wait, and a connection that may be silent for 0 seconds is always dead.
        guard options.pingInterval > 0, options.pingInterval.isFinite, options.silenceTimeout > 0 else {
            end(TradersPostStreamError(kind: .invalidCommand, message: "StreamOptions.pingInterval and silenceTimeout must be more than 0 seconds."))
            return
        }

        if book.update({ book in book.entries.contains { $0.subscription.isEmptyQuotes && !book.emptied.contains($0.number) } }) {
            end(StreamSubscription.emptyQuotes)
            return
        }

        while !stop.isRaised {
            failure.update { $0 = nil }
            var outcome = await cycle()

            if case let .idle(reason, cause, upFor) = outcome {
                // With nothing subscribed it ends. Decided under the lock `subscribe` takes, so one made meanwhile is not lost.
                let over = book.update { book -> Bool in
                    book.ended = book.entries.isEmpty

                    return book.ended
                }

                if over {
                    try? await queue.push(.ended(.idle(reason: reason)))
                    queue.finish()
                    return
                }

                outcome = .retry(cause: cause, wait: nil, upFor: upFor)
            }

            switch outcome {
            case .stopped:
                end()
                return
            case let .fatal(error):
                end(error)
                return
            case .idle:
                return
            case let .retry(cause, wait, upFor):
                // Only a connection that stayed up starts the back-off over: one that closes at once, with whatever code, does not.
                if upFor >= options.stableAfter {
                    attempt = 0
                }

                if let max = options.maxAttempts, attempt >= max {
                    end(TradersPostStreamError(kind: .gaveUp, message: "The stream gave up after \(attempt) failed attempts in a row."))
                    return
                }

                // What the server asked (`Retry-After`, a `goodbye`) can only make the wait longer than the back-off, and it is never sooner
                // than `minReconnectDelay`, even after a clean close, a `Retry-After: 0` or a back-off set to 0: no tight loop.
                let delay = max(options.minReconnectDelay, max(wait ?? 0, backoff(attempt)))
                attempt += 1

                do {
                    try await queue.push(.reconnecting(StreamReconnect(attempt: attempt, delay: delay, cause: cause, error: failure.value)))
                } catch {
                    end()
                    return
                }

                do {
                    // The wait ends at once when the stream is stopped, and a wait that fails (cancelled) ends the stream.
                    guard try await race({ [clock] in try await clock.sleep(for: delay) }, stop: stop) != nil else {
                        end()
                        return
                    }
                } catch {
                    end()
                    return
                }
            }
        }

        end()
    }

    /// Marks the stream over before the reader hears of it.
    private func end(_ error: (any Error)? = nil) {
        book.update { $0.ended = true }
        queue.finish(error)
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
            // A transport that ignores cancellation may connect after the stream was closed: nobody else would close that connection.
            let connecting: @Sendable () async throws -> any StreamConnection = { [transport, stop] in
                let opened = try await transport.connect(request)

                if stop.isRaised { await opened.close(code: 1000, reason: "") }

                return opened
            }

            guard let opened = try await race(connecting, stop: stop) else {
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

                return .fatal(TradersPostStreamError(kind: .session, message: "The gateway refused the connection (HTTP \(status)): \(refused.message)", underlying: refused))
            }

            return .retry(cause: .refused(status: refused.status), wait: refused.retryAfter.map { min($0, Self.longestRetryAfter) }, upFor: 0)
        } catch let unavailable as StreamTransportUnavailable {
            return .fatal(TradersPostStreamError(kind: .unavailable, message: unavailable.message))
        } catch {
            return .retry(cause: .failed(Self.describe(error)), wait: nil, upFor: 0)
        }

        if let negotiated = connection.negotiatedSubprotocol, negotiated != session.subprotocol {
            book.update { $0.ended = true }
            await connection.close(code: 1002, reason: "subprotocol")

            return .fatal(TradersPostStreamError(kind: .unavailable, message: "The server did not speak the subprotocol the stream session names."))
        }

        return await live(connection)
    }

    private func sessionFailure(_ error: TradersPostError) -> Cycle {
        failure.update { $0 = error }

        if error.fromTokenProvider, connected.value {
            return .retry(cause: .session(error.message), wait: nil, upFor: 0)
        }

        // A 408 says the request took too long to arrive, not that it is refused.
        if error.status == 408 {
            return .retry(cause: .session(error.message), wait: error.retryAfter.map { min($0, Self.longestRetryAfter) }, upFor: 0)
        }

        switch error.kind {
        // `.decoding` is an answer cut short or replaced on the way (a proxy's page): the next one may be whole.
        case .rateLimited, .server, .connection, .timeout, .decoding:
            return .retry(cause: .session(error.message), wait: error.retryAfter.map { min($0, Self.longestRetryAfter) }, upFor: 0)
        default:
            return .fatal(TradersPostStreamError(kind: .session, message: "A streaming session could not be opened: \(error.message)", underlying: error))
        }
    }

    private func live(_ connection: any StreamConnection) async -> Cycle {
        let state = Locked(Live(lastSeen: clock.now))
        let over = Latch()
        let renewals = AsyncStream<Date>.makeStream()

        // Forgotten with the connection, or every reconnect would leave its own on the stream's latch for as long as the stream runs.
        let registration = stop.onRaise { over.raise() }
        defer { stop.forget(registration) }
        book.update { book in
            book.ready = false
            book.everSent.formUnion(book.sent.keys)
            book.narrowed = []
            book.sent = [:]
            book.serverIds = [:]
            book.refused = []
            book.doomed = []
            book.modifies = [:]
        }
        let link = CommandLink(connection, clock: clock, over: over)
        current.update { $0 = link }

        let heartbeat = Task { [clock, options] in
            var sincePing: TimeInterval = 0

            while !Task.isCancelled {
                // Silence is looked for at least every `silenceTimeout`, however far apart the pings are.
                let wait = min(options.pingInterval - sincePing, options.silenceTimeout)

                do {
                    try await clock.sleep(for: wait)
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

                sincePing += wait

                guard sincePing >= options.pingInterval else { continue }

                sincePing = 0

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

                // An end that is not ahead says nothing: the gateway closes the connection at its end, and the reconnect takes over.
                guard left > 0 else { continue }

                do {
                    try await clock.sleep(for: max(left - options.renewBefore, left / 2, Self.shortestRenewWait))
                    number += 1

                    // A token provider that failed is asked again after the back-off. Any other failed renewal must not end the loop:
                    // the socket then ends with its session and the stream reconnects.
                    let next: StreamingSession
                    var failures = 0

                    while true {
                        do {
                            // Not waited for once the connection is over: closing does not hang on a request nobody can cancel.
                            guard let opened = try await race({ [sessions] in try await sessions() }, stop: over) else { return }

                            next = opened
                            break
                        } catch let error as TradersPostError where error.fromTokenProvider {
                            try await clock.sleep(for: max(options.minReconnectDelay, backoff(failures)))
                            failures += 1
                        }
                    }

                    let ticket = endpoint == .market ? next.endpoints.market?.ticket : next.endpoints.trading?.ticket

                    if let ticket {
                        let command = StreamCommand.reauthorize(id: "r\(number)", ticket: ticket)
                        // Ahead of what waits: the connection ends with its session.
                        await link.send({ command }, first: true)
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
                case let .modified(value):
                    book.update { $0.settle(value.id, refused: false) }
                case let .error(value):
                    if let id = value.id {
                        book.update { $0.settle(id, refused: true) }
                    }
                case let .accessChanged(value):
                    book.update { $0.changeAccess(value) }
                default:
                    break
                }

                // Settled before the consumer hears of the answer: a change it makes then comes after it.
                switch message {
                case let .hello(value):
                    state.update { $0.helloAt = clock.now }
                    connected.update { $0 = true }
                    unauthorized.update { $0 = 0 }
                    if let expiresAt = value.expiresAt {
                        renewals.continuation.yield(expiresAt)
                    }
                    let doomed = book.update { $0.greet(value.accounts) }
                    subscribeAll(on: link, doomed: Set(doomed))
                case let .subscribed(value):
                    follow(value, on: link)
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

                // It changed while it was on its way (by `update`, or an account of it was removed): asked again as it is now, and
                // not reported.
                if resubscribe(refusedBy: message, on: link) {
                    await link.settle()
                    continue readLoop
                }

                // What can go at once is written before the consumer hears of this message. Never a wait for a turn.
                await link.settle()

                let refusal = refusalOf(message)

                if await deliver(.message(message), state: state) == false {
                    break readLoop
                }

                // Asked after the delivery, so that a subscribe the consumer has made by now counts.
                // The stream is over from here on: closing the socket takes a while, and a `subscribe` made meanwhile is never sent.
                if let refusal, book.update({ book -> Bool in
                    book.ended = book.entries.allSatisfy { book.refused.contains($0.number) }

                    return book.ended
                }) {
                    outcome = .fatal(refusal)
                }
            case let .binary(data):
                let raw = StreamMessageParser.unknown(type: nil, data: data, problem: "binary frame", decoder: decoder)

                if await deliver(.message(raw), state: state) == false {
                    break readLoop
                }
            case let .closed(code, reason):
                let decided = decide(code: code, reason: reason, state: state.value)

                if case .fatal = decided {
                    book.update { $0.ended = true }
                }

                outcome = decided
            }
        }

        // The connection is over: stop everything that belongs to it, and wait for it, so nothing outlives the stream.
        over.raise()
        book.update { $0.ready = false }
        current.update { $0 = nil }
        heartbeat.cancel()
        renewal.cancel()
        renewals.continuation.finish()
        // Closed before the writer is waited for: a write the peer does not take ends only with the socket.
        await connection.close(code: 1000, reason: "")
        await link.end()
        await heartbeat.value
        await renewal.value

        // A socket that opened and never said `hello` was not up, however long it stayed.
        let upFor = state.value.helloAt.map { clock.now.timeIntervalSince($0) } ?? 0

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

        if case let .idle(reason, cause, _) = cycle {
            return .idle(reason: reason, cause: cause, upFor: upFor)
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
            return .idle(reason: state.goodbyeReason ?? reason, cause: closed, upFor: 0)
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

                return .retry(cause: closed, wait: min(seconds + options.random() * 1.5 * seconds, Self.longestRetryAfter), upFor: 0)
            }

            return .retry(cause: closed, wait: nil, upFor: 0)
        }
    }

    /// Asks for everything this connection has not asked for, each when its turn comes.
    private func subscribeAll(on link: CommandLink, doomed: Set<Int>) {
        let numbers = book.update { book -> [Int] in
            book.ready = true
            // All of them count as asked for, written yet or not: the next `hello` takes what was removed out of them.
            book.everSent.formUnion(book.entries.map(\.number))
            book.doomed = doomed

            // Never sent, so never refused: nothing to tell.
            for number in doomed where book.emptied.contains(number) {
                book.drop(number)
            }

            return book.entries.map(\.number).filter { book.sent[$0] == nil && !book.emptied.contains($0) }
        }

        for number in numbers {
            link.post(subscribeCommand(number))
        }
    }

    /// The `subscribe` of a subscription, made when it is written: it counts as sent from then. None when it was withdrawn, has no
    /// symbol or was sent meanwhile.
    private func subscribeCommand(_ number: Int) -> @Sendable () -> String? {
        { [book] in
            book.update { book -> String? in
                guard let entry = book.entries.first(where: { $0.number == number }), book.sent[number] == nil, !book.emptied.contains(number) else { return nil }

                book.sent[number] = entry.subscription

                if book.doomed.remove(number) != nil { book.drop(number) }

                return entry.subscription.command(id: "s\(number)")
            }
        }
    }

    /// Whether this refuses a `subscribe` that has changed since it was sent, which is then asked for again. The gateway's limits are
    /// never tried again: the caller must see them.
    private func resubscribe(refusedBy message: StreamMessage, on link: CommandLink) -> Bool {
        guard case let .error(refused) = message, refused.code != "limit_exceeded", let id = refused.id, id.hasPrefix("s"), let number = Int(id.dropFirst()) else { return false }

        let again = book.update { book -> Bool in
            guard let entry = book.entries.first(where: { $0.number == number }), let sent = book.sent[number], book.serverIds[number] == nil else { return false }

            let narrowed = refused.code == "not_found" && book.narrowed.remove(number) != nil

            guard narrowed || sent != entry.subscription else { return false }

            book.sent[number] = nil

            return true
        }

        if again { link.post(subscribeCommand(number)) }

        return again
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
    private func follow(_ answer: StreamSubscribed, on link: CommandLink) {
        guard answer.id.hasPrefix("s"), let number = Int(answer.id.dropFirst()) else { return }

        // Queued under the lock, so that no change made meanwhile is written ahead of this.
        book.update { book in
            guard let entry = book.entries.first(where: { $0.number == number }) else {
                let command = StreamCommand.unsubscribe(id: nextCommandId("u"), subscriptionId: answer.subscriptionId)
                link.post { command }

                return
            }

            book.serverIds[number] = answer.subscriptionId
            book.narrowed.remove(number)

            guard let sent = book.sent[number], sent != entry.subscription else { return }

            book.sent[number] = entry.subscription

            let id = nextCommandId("m")
            book.modifies[id] = (number, entry.subscription.changes(to: sent))

            let command = StreamCommand.modify(id: id, subscriptionId: answer.subscriptionId, change: sent.changes(to: entry.subscription))
            link.post { command }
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
