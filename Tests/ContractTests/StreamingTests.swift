import XCTest
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
@testable import TradersPost

// The stream against a fake transport and a manual clock: no network and no real time.

private let start = ISO8601DateFormatter().date(from: "2026-01-02T15:04:06Z")!

private final class ManualClock: StreamClock, @unchecked Sendable {
    private let lock = NSLock()
    private var current = start
    private var sleepers: [(id: Int, seconds: TimeInterval, deadline: Date, continuation: CheckedContinuation<Void, any Error>)] = []
    private var next = 0

    var now: Date {
        lock.lock()
        defer { lock.unlock() }

        return current
    }

    /// Whether a task is parked in a sleep of exactly this length: the back-off after `reconnecting` is told by its delay, so it is not
    /// taken for the heartbeat or the renewal of the connection that just ended, which may not have been cancelled yet.
    func isSleeping(for seconds: TimeInterval) -> Bool {
        lock.lock()
        defer { lock.unlock() }

        return sleepers.contains { $0.seconds == seconds }
    }

    var sleeping: Int {
        lock.lock()
        defer { lock.unlock() }

        return sleepers.count
    }

    func sleep(for seconds: TimeInterval) async throws {
        let id = register()

        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                park(id, seconds, continuation)
            }
        } onCancel: {
            cancel(id)
        }
    }

    private func register() -> Int {
        lock.lock()
        defer { lock.unlock() }
        next += 1

        return next
    }

    private func park(_ id: Int, _ seconds: TimeInterval, _ continuation: CheckedContinuation<Void, any Error>) {
        lock.lock()
        if Task.isCancelled || seconds <= 0 {
            lock.unlock()
            if Task.isCancelled { continuation.resume(throwing: CancellationError()) } else { continuation.resume() }
            return
        }
        sleepers.append((id, seconds, current.addingTimeInterval(seconds), continuation))
        lock.unlock()
    }

    private func cancel(_ id: Int) {
        lock.lock()
        let found = sleepers.firstIndex { $0.id == id }.map { sleepers.remove(at: $0) }
        lock.unlock()
        found?.continuation.resume(throwing: CancellationError())
    }

    /// Moves time forward, waking the sleepers that are due, earliest first.
    ///
    /// A woken task runs on another thread, and yielding does not wait for it. `repeating` names the length of a sleep that its task takes
    /// again right after it wakes (the heartbeat): the clock then waits until that new sleep is parked before it moves on, so the time never
    /// runs past a deadline that is not registered yet and the woken task always sees the time it was woken at.
    func advance(by seconds: TimeInterval, repeating: TimeInterval? = nil) async {
        let target = now.addingTimeInterval(seconds)

        while let (due, id, length) = popDue(until: target) {
            due.resume()

            if length == repeating {
                let deadline = Date().addingTimeInterval(60)
                while !parked(after: id, seconds: length), Date() < deadline { await Task.yield() }
            } else {
                await settle()
            }
        }
    }

    private func parked(after id: Int, seconds: TimeInterval) -> Bool {
        lock.lock()
        defer { lock.unlock() }

        return sleepers.contains { $0.id > id && $0.seconds == seconds }
    }

    private func popDue(until target: Date) -> (CheckedContinuation<Void, any Error>, Int, TimeInterval)? {
        lock.lock()
        defer { lock.unlock() }

        guard let due = sleepers.filter({ $0.deadline <= target }).min(by: { $0.deadline < $1.deadline }) else {
            current = target

            return nil
        }

        sleepers.removeAll { $0.id == due.id }
        current = max(current, due.deadline)

        return (due.continuation, due.id, due.seconds)
    }

    /// Lets the tasks that were woken run to their next wait.
    func settle() async {
        for _ in 0..<200 { await Task.yield() }
    }
}

private final class FakeConnection: StreamConnection, @unchecked Sendable {
    private let lock = NSLock()
    private let frames: AsyncStream<StreamFrame>
    private let feed: AsyncStream<StreamFrame>.Continuation
    private var iterator: AsyncStream<StreamFrame>.Iterator
    private var sentTexts: [String] = []
    private var closedWith: Int?
    private var received = 0
    private var asked = 0

    let negotiatedSubprotocol: String? = "traderspost.v1"

    init() {
        let made = AsyncStream<StreamFrame>.makeStream()
        frames = made.stream
        feed = made.continuation
        iterator = made.stream.makeAsyncIterator()
    }

    var sent: [String] {
        lock.lock()
        defer { lock.unlock() }

        return sentTexts
    }

    var clientClosedWith: Int? {
        lock.lock()
        defer { lock.unlock() }

        return closedWith
    }

    var receives: Int {
        lock.lock()
        defer { lock.unlock() }

        return received
    }

    /// Whether the reader has handled every frame it was given and waits for the next: a receive was asked for that no frame answered.
    var idle: Bool {
        lock.lock()
        defer { lock.unlock() }

        return asked > received
    }

    func push(_ text: String) { feed.yield(.text(text)) }
    func closeFromServer(_ code: Int) { feed.yield(.closed(code: code, reason: nil)); feed.finish() }

    func receive() async throws -> StreamFrame {
        ask()

        guard let frame = await iterator.next() else {
            return .closed(code: 1000, reason: nil)
        }

        bump()

        return frame
    }

    private func ask() {
        lock.lock()
        asked += 1
        lock.unlock()
    }

    private func bump() {
        lock.lock()
        received += 1
        lock.unlock()
    }

    func send(_ text: String) async throws {
        record(text)
    }

    private func record(_ text: String) {
        lock.lock()
        sentTexts.append(text)
        lock.unlock()
    }

    func close(code: Int, reason: String) async {
        mark(code)
        feed.finish()
    }

    private func mark(_ code: Int) {
        lock.lock()
        if closedWith == nil { closedWith = code }
        lock.unlock()
    }
}

/// A connection whose socket fails the way URLSession's does: with an NSError that carries addresses and task objects in its userInfo.
private final class FailingConnection: StreamConnection, @unchecked Sendable {
    let negotiatedSubprotocol: String? = "traderspost.v1"

    func receive() async throws -> StreamFrame {
        throw NSError(domain: NSPOSIXErrorDomain, code: 57, userInfo: [NSLocalizedDescriptionKey: "Socket is not connected", "NSErrorFailingURLStringKey": "ws://127.0.0.1:18841/stream/trading", "task": "LocalWebSocketTask <65EA7C78>"])
    }

    func send(_ text: String) async throws {}
    func close(code: Int, reason: String) async {}
}

private final class FakeTransport: StreamTransport, @unchecked Sendable {
    enum Step {
        case connection(FakeConnection)
        case custom(any StreamConnection)
        case failure(any Error)
    }

    private let lock = NSLock()
    private var steps: [Step]
    private var requests: [StreamConnectRequest] = []

    init(_ steps: [Step]) {
        self.steps = steps
    }

    var connects: [StreamConnectRequest] {
        lock.lock()
        defer { lock.unlock() }

        return requests
    }

    func connect(_ request: StreamConnectRequest) async throws -> any StreamConnection {
        let step = take(request)

        switch step {
        case let .connection(connection): return connection
        case let .custom(connection): return connection
        case let .failure(error): throw error
        case nil: throw StreamTransportUnavailable("no more connections in the script")
        }
    }

    private func take(_ request: StreamConnectRequest) -> Step? {
        lock.lock()
        defer { lock.unlock() }
        requests.append(request)

        return steps.isEmpty ? nil : steps.removeFirst()
    }
}

private final class Sessions: @unchecked Sendable {
    private let lock = NSLock()
    private(set) var opened = 0
    var failure: (any Error)?
    var expiresIn: TimeInterval = 900
    var ticketExpiresAt = "2026-01-02T15:05:05Z"

    func open() async throws -> StreamingSession {
        let count = bump()

        if let failure { throw failure }

        let json = """
        {"subprotocol":"traderspost.v1","endpoints":{"market":{"url":"wss://stream.test/stream/market","ticket":"ticket-\(count)","expires_at":"\(ticketExpiresAt)"},"trading":{"url":"wss://stream.test/stream/trading","ticket":"trading-ticket-\(count)","expires_at":"\(ticketExpiresAt)"}},"accounts":[],"limits":{"max_connections":2,"max_subscriptions":25,"max_symbols":100,"max_message_bytes":16384}}
        """

        return try CodableHelper().jsonDecoder.decode(StreamingSession.self, from: Data(json.utf8))
    }

    private func bump() -> Int {
        lock.lock()
        defer { lock.unlock() }
        opened += 1

        return opened
    }
}

private let paperAccountId = "7b2e4c10-9d3a-4f58-8a61-2c5d0e9f1b34"

/// A session of a user with only a TradersPost Paper account: it carries quotes, so the market endpoint alone.
private func marketOnlySession() async throws -> StreamingSession {
    var session = try await Sessions().open()
    session.endpoints.trading = nil
    session.accounts = [StreamingAccount(connectionAccountId: paperAccountId, mode: .paper, brokerSlug: "traderspost", platformBrokerSlug: "traderspost", name: "Paper", channels: [.quotes])]
    XCTAssertEqual(session.accounts.first?.channels, [.quotes])
    XCTAssertNil(session.endpoints.trading)

    return session
}

private func hello(expiresIn: TimeInterval = 900) -> String {
    let formatter = ISO8601DateFormatter()

    return #"{"type":"hello","ts":"\#(formatter.string(from: start))","protocol":"traderspost.stream.v1","session_id":"ses_1","expires_at":"\#(formatter.string(from: start.addingTimeInterval(expiresIn)))","heartbeat_interval_ms":25000,"limits":{"max_subscriptions":25,"max_symbols":100,"max_message_bytes":16384},"accounts":[],"sources":[]}"#
}

private let quote = #"{"type":"quote","ts":"2026-01-02T15:04:07Z","subscriptions":["s1"],"source":{"connection_account_id":"5d1a7c93-0b8e-4a26-b7f4-6e3c9d02a148","mode":"paper","broker_slug":"alpaca","platform_broker_slug":"alpaca"},"data":{"symbol":"AAPL","asset_class":"us_equity","bid":"189.10","ask":"189.12","last":"189.11","mark":null,"quoted_at":"2026-01-02T15:04:07Z","status":"realtime","source":null}}"#

final class StreamingTests: XCTestCase {
    private func options(random: @escaping @Sendable () -> Double = { 0 }) -> StreamOptions {
        var options = StreamOptions()
        options.random = random

        return options
    }

    private func stream(
        _ transport: FakeTransport,
        sessions: Sessions = Sessions(),
        clock: ManualClock = ManualClock(),
        endpoint: StreamEndpoint = .market,
        subscriptions: [StreamSubscription] = [.quotes(["AAPL"])],
        options: StreamOptions? = nil
    ) -> TradersPostStream {
        TradersPostStream(endpoint: endpoint, subscriptions: subscriptions, options: options ?? self.options(), sessions: { try await sessions.open() }, transport: transport, clock: clock)
    }

    private func until(_ message: String = "", file: StaticString = #filePath, line: UInt = #line, _ condition: () -> Bool) async {
        // Waits for the other tasks, which run on other threads: how many yields that takes depends on the machine, so only a deadline
        // far beyond any healthy run ends the wait (a failure then, never a pass), and nothing is ever slept for.
        let deadline = Date().addingTimeInterval(60)

        while Date() < deadline {
            if condition() { return }
            await Task.yield()
        }

        XCTFail("timed out waiting for \(message)", file: file, line: line)
    }

    /// Moves time forward in steps of ten seconds with a pong from the server in each, so the connection is never taken for dead.
    private func advanceAlive(_ clock: ManualClock, _ connection: FakeConnection, by seconds: TimeInterval) async {
        var left = seconds

        while left > 0 {
            let step = min(10, left)
            let before = connection.receives
            connection.push(#"{"type":"pong","id":"p"}"#)
            // The reader has stamped the pong and waits again: the heartbeat then finds the silence it should.
            await until("the pong handled") { connection.receives > before && connection.idle }
            await clock.advance(by: step, repeating: 20)
            left -= step
        }
    }

    private func nextEvent(_ iterator: inout TradersPostStream.Iterator) async throws -> StreamEvent? {
        try await iterator.next()
    }

    // MARK: connect and subscribe

    func testItConnectsWithTheSubprotocolAndTheTicketOfItsEndpointAndSubscribesAfterHello() async throws {
        let connection = FakeConnection()
        let transport = FakeTransport([.connection(connection)])
        let stream = stream(transport, endpoint: .trading, subscriptions: [.ordersAndPositions()])
        var iterator = stream.makeAsyncIterator()

        connection.push(hello())
        let first = try await nextEvent(&iterator)

        guard case .message(.hello(let hello)) = first else { return XCTFail("expected hello, got \(String(describing: first))") }
        XCTAssertEqual(hello.sessionId, "ses_1")

        await until("the subscribe") { connection.sent.count >= 1 }

        let request = try XCTUnwrap(transport.connects.first)
        XCTAssertEqual(request.url.absoluteString, "wss://stream.test/stream/trading")
        XCTAssertEqual(request.subprotocol, "traderspost.v1")
        XCTAssertEqual(request.headers["Authorization"], "Bearer trading-ticket-1")
        XCTAssertFalse(request.description.contains("trading-ticket-1"), "the ticket is not in a description")

        let command = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(connection.sent[0].utf8)) as? [String: Any])
        XCTAssertEqual(command["op"] as? String, "subscribe")
        XCTAssertEqual(command["channels"] as? [String], ["orders", "positions"])

        await stream.close()
    }

    func testQuotesOrdersAndUnknownMessagesAreTypedAndNothingCrashesTheStream() async throws {
        let connection = FakeConnection()
        let stream = stream(FakeTransport([.connection(connection)]))
        var iterator = stream.makeAsyncIterator()

        connection.push(hello())
        connection.push(quote)
        connection.push(#"{"type":"from_the_future","x":1}"#)
        connection.push(#"{"type":"quote","ts":"nonsense"}"#)
        connection.push("not json")
        connection.push(#"{"type":"pong","id":"p"}"#)
        connection.push(#"{"type":"account.status","ts":"2026-01-02T15:04:07Z","connection_account_id":"c1","mode":"live","broker_slug":"topstep","platform_broker_slug":"projectx","channel":"quotes","state":"brand_new_state"}"#)

        _ = try await nextEvent(&iterator)

        guard case .message(.quote(let q)) = try await nextEvent(&iterator) else { return XCTFail("expected a quote") }
        XCTAssertEqual(q.quote.symbol, "AAPL")
        XCTAssertEqual(q.quote.last, "189.11")
        XCTAssertEqual(q.source.platformBrokerSlug, "alpaca")

        guard case .message(.unknown(let future)) = try await nextEvent(&iterator) else { return XCTFail("expected unknown") }
        XCTAssertEqual(future.type, "from_the_future")
        XCTAssertEqual(future.raw, .dictionary(["type": .string("from_the_future"), "x": .int(1)]))

        guard case .message(.unknown(let broken)) = try await nextEvent(&iterator) else { return XCTFail("expected unknown") }
        XCTAssertEqual(broken.type, "quote")
        XCTAssertNotNil(broken.problem)

        guard case .message(.unknown(let notJSON)) = try await nextEvent(&iterator) else { return XCTFail("expected unknown") }
        XCTAssertEqual(notJSON.raw, .string("not json"))

        // The pong is liveness and not delivered: the next event is the status, whose state is kept as it came.
        guard case .message(.accountStatus(let status)) = try await nextEvent(&iterator) else { return XCTFail("expected a status") }
        XCTAssertEqual(status.state, .unrecognized("brand_new_state"))
        XCTAssertEqual(status.account?.platformBrokerSlug, "projectx")

        await stream.close()
    }

    // MARK: reconnecting

    func testAConnectionThatEndsIsReplacedByANewOneWithANewSessionAndTheSubscriptionsAgain() async throws {
        let first = FakeConnection()
        let second = FakeConnection()
        let transport = FakeTransport([.connection(first), .connection(second)])
        let sessions = Sessions()
        let clock = ManualClock()
        let stream = stream(transport, sessions: sessions, clock: clock)
        var iterator = stream.makeAsyncIterator()

        first.push(hello())
        _ = try await nextEvent(&iterator)
        first.closeFromServer(1006)

        guard case .reconnecting(let reconnect) = try await nextEvent(&iterator) else { return XCTFail("expected reconnecting") }
        XCTAssertEqual(reconnect.attempt, 1)
        XCTAssertEqual(reconnect.delay, 1, "the first back-off is a second (and no jitter with a fixed random)")

        await until("the back-off sleep") { clock.isSleeping(for: 1) }
        await clock.advance(by: 1)

        second.push(hello())
        _ = try await nextEvent(&iterator)
        await until("the second subscribe") { second.sent.count >= 1 }

        XCTAssertEqual(sessions.opened, 2, "a ticket works once: every connection has a session of its own")
        XCTAssertEqual(transport.connects.map(\.headers["Authorization"]), ["Bearer ticket-1", "Bearer ticket-2"])
        XCTAssertEqual(first.sent.first, second.sent.first, "the same subscription is sent again")

        await stream.close()
    }

    func testTheBackoffDoublesToItsLimitAndAConnectionThatStayedUpStartsItOver() async throws {
        let connections = (0..<5).map { _ in FakeConnection() }
        let clock = ManualClock()
        let stream = stream(FakeTransport(connections.map { .connection($0) }), clock: clock)
        var iterator = stream.makeAsyncIterator()
        var delays: [TimeInterval] = []

        for index in 0..<3 {
            connections[index].closeFromServer(1006)
            guard case .reconnecting(let r) = try await nextEvent(&iterator) else { return XCTFail("expected reconnecting") }
            delays.append(r.delay)
            await until("sleep") { clock.isSleeping(for: r.delay) }
            await clock.advance(by: r.delay)
        }

        XCTAssertEqual(delays, [1, 2, 4])

        // The fourth connection stays up for a minute: the back-off starts again at a second.
        connections[3].push(hello())
        _ = try await nextEvent(&iterator)
        await clock.advance(by: 19)
        await clock.advance(by: 19)
        await clock.advance(by: 19)
        connections[3].push(quote)
        _ = try await nextEvent(&iterator)
        connections[3].closeFromServer(1006)

        guard case .reconnecting(let after) = try await nextEvent(&iterator) else { return XCTFail("expected reconnecting") }
        XCTAssertEqual(after.delay, 1)

        await stream.close()
    }

    func testAGoodbyeWithReconnectAfterIsWaitedForWithJitterAndTheCloseOfAServerRestartIsRetried() async throws {
        let first = FakeConnection()
        let clock = ManualClock()
        let stream = stream(FakeTransport([.connection(first), .connection(FakeConnection())]), clock: clock, options: options(random: { 0.5 }))
        var iterator = stream.makeAsyncIterator()

        first.push(hello())
        _ = try await nextEvent(&iterator)
        first.push(#"{"type":"goodbye","ts":"2026-01-02T15:04:07Z","reason":"restart","reconnect_after_ms":4000}"#)
        _ = try await nextEvent(&iterator)
        first.closeFromServer(4503)

        guard case .reconnecting(let reconnect) = try await nextEvent(&iterator) else { return XCTFail("expected reconnecting") }
        XCTAssertEqual(reconnect.delay, 4 + 0.5 * 1.5 * 4, accuracy: 0.001, "the wait and jitter of up to 1.5 times it")

        await stream.close()
    }

    func testAHandshakeRefusedWithRetryAfterIsWaitedFor() async throws {
        let clock = ManualClock()
        let stream = stream(FakeTransport([.failure(StreamHandshakeFailure(status: 503, retryAfter: 7, message: "busy"))]), clock: clock)
        var iterator = stream.makeAsyncIterator()

        guard case .reconnecting(let reconnect) = try await nextEvent(&iterator) else { return XCTFail("expected reconnecting") }
        XCTAssertEqual(reconnect.delay, 7)

        if case .refused(let status) = reconnect.cause { XCTAssertEqual(status, 503) } else { XCTFail("expected refused") }

        await stream.close()
    }

    func testTheBackoffIsInterruptedByClose() async throws {
        let connection = FakeConnection()
        let transport = FakeTransport([.connection(connection), .connection(FakeConnection())])
        let clock = ManualClock()
        let stream = stream(transport, clock: clock)
        var iterator = stream.makeAsyncIterator()

        connection.closeFromServer(1006)
        guard case .reconnecting(let reconnect) = try await nextEvent(&iterator) else { return XCTFail("expected reconnecting") }
        await until("the back-off sleep") { clock.isSleeping(for: reconnect.delay) }

        await stream.close()

        let end = try await nextEvent(&iterator)
        XCTAssertNil(end)
        XCTAssertEqual(transport.connects.count, 1, "no connection after close")
        XCTAssertEqual(clock.sleeping, 0, "the sleep was cancelled, not left")
    }

    // MARK: close codes

    private func failure(afterClose code: Int, options: StreamOptions? = nil) async throws -> (any Error)? {
        let connection = FakeConnection()
        let stream = stream(FakeTransport([.connection(connection)]), options: options)
        var iterator = stream.makeAsyncIterator()

        connection.push(hello())
        _ = try await nextEvent(&iterator)
        connection.closeFromServer(code)

        do {
            while let event = try await nextEvent(&iterator) {
                if case .reconnecting = event { return nil }
            }
        } catch {
            return error
        }

        return nil
    }

    func testTheCodesThatMustNotBeRetriedEndTheStreamWithAnError() async throws {
        let revoked = try await failure(afterClose: 4403) as? TradersPostStreamError
        XCTAssertEqual(revoked?.kind, .accessRemoved)
        XCTAssertEqual(revoked?.closeCode, 4403)

        let protocolError = try await failure(afterClose: 4400) as? TradersPostStreamError
        XCTAssertEqual(protocolError?.kind, .protocolError)

        let replaced = try await failure(afterClose: 4409) as? TradersPostStreamError
        XCTAssertEqual(replaced?.kind, .replaced, "a replaced connection is surfaced and not reconnected by default")
    }

    func testReplacedCanBeReconnectedOnRequestAndTheOtherCodesReconnect() async throws {
        var options = self.options()
        options.reconnectWhenReplaced = true

        for code in [4409, 4401, 4408, 4429, 4500, 4509, 1000] {
            let error = try await failure(afterClose: code, options: code == 4409 ? options : nil)
            XCTAssertNil(error, "\(code) is followed by a reconnect")
        }
    }

    func testIdleEndsTheStreamWithoutAnErrorAndWithoutReconnecting() async throws {
        let connection = FakeConnection()
        let transport = FakeTransport([.connection(connection)])
        let stream = stream(transport)
        var iterator = stream.makeAsyncIterator()

        connection.push(hello())
        _ = try await nextEvent(&iterator)
        connection.push(#"{"type":"goodbye","ts":"2026-01-02T15:04:07Z","reason":"idle","reconnect_after_ms":1000}"#)
        _ = try await nextEvent(&iterator)
        connection.closeFromServer(4410)

        guard case .ended(.idle(let reason)) = try await nextEvent(&iterator) else { return XCTFail("expected ended") }
        XCTAssertEqual(reason, "idle")
        let end = try await nextEvent(&iterator)
        XCTAssertNil(end)
        XCTAssertEqual(transport.connects.count, 1)
    }

    // MARK: sessions

    func testASessionThatCannotBeOpenedForGoodIsFatalAndOneThatMayPassIsRetried() async throws {
        let denied = Sessions()
        denied.failure = TradersPostError(kind: .permission, status: 403, code: "insufficient_scope", message: "no scope")
        let fatal = stream(FakeTransport([]), sessions: denied)
        var iterator = fatal.makeAsyncIterator()

        do {
            _ = try await nextEvent(&iterator)
            XCTFail("expected a failure")
        } catch let error as TradersPostStreamError {
            XCTAssertEqual(error.kind, .session)
            XCTAssertEqual(error.code, "insufficient_scope", "the problem code tells a missing scope from no_streamable_accounts")
            XCTAssertEqual(error.status, 403)
        }

        let busy = Sessions()
        busy.failure = TradersPostError(kind: .server, status: 503, code: nil, message: "later", retryAfter: 9)
        let retrying = stream(FakeTransport([]), sessions: busy)
        var again = retrying.makeAsyncIterator()

        guard case .reconnecting(let reconnect) = try await nextEvent(&again) else { return XCTFail("expected reconnecting") }
        XCTAssertEqual(reconnect.delay, 9)
        await retrying.close()
    }

    func testATokenWithoutTheScopeOfTheEndpointFails() async throws {
        let sessions = Sessions()
        let stream = TradersPostStream(
            endpoint: .market, subscriptions: [], options: options(),
            sessions: {
                var session = try await sessions.open()
                session.endpoints.market = nil
                return session
            },
            transport: FakeTransport([]), clock: ManualClock()
        )
        var iterator = stream.makeAsyncIterator()

        do {
            _ = try await nextEvent(&iterator)
            XCTFail("expected a failure")
        } catch let error as TradersPostStreamError {
            XCTAssertEqual(error.kind, .noScope)
        }
    }

    func testAMarketOnlySessionOfAPaperAccountDeliversItsQuotesForAllAccounts() async throws {
        let connection = FakeConnection()
        let transport = FakeTransport([.connection(connection)])
        let stream = TradersPostStream(
            endpoint: .market, subscriptions: [.quotes(["AAPL"])], options: options(),
            sessions: { try await marketOnlySession() }, transport: transport, clock: ManualClock()
        )
        var iterator = stream.makeAsyncIterator()

        let paperHello = hello().replacingOccurrences(of: #""accounts":[]"#, with: #""accounts":[{"connection_account_id":"\#(paperAccountId)","mode":"paper","broker_slug":"traderspost","platform_broker_slug":"traderspost","channels":["quotes"]}]"#)
        connection.push(paperHello)
        connection.push(quote.replacingOccurrences(of: #""connection_account_id":"5d1a7c93-0b8e-4a26-b7f4-6e3c9d02a148","mode":"paper","broker_slug":"alpaca","platform_broker_slug":"alpaca""#, with: #""connection_account_id":"\#(paperAccountId)","mode":"paper","broker_slug":"traderspost","platform_broker_slug":"traderspost""#))

        guard case .message(.hello(let hello)) = try await nextEvent(&iterator) else { return XCTFail("expected hello") }
        XCTAssertEqual(hello.accounts.map(\.connectionAccountId), [paperAccountId])
        XCTAssertEqual(hello.accounts.first?.channels, [.quotes])

        await until("the subscribe") { connection.sent.count >= 1 }

        let command = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(connection.sent[0].utf8)) as? [String: Any])
        XCTAssertEqual(command["channels"] as? [String], ["quotes"])
        XCTAssertNil(command["accounts"], "accounts all is the default")

        guard case .message(.quote(let q)) = try await nextEvent(&iterator) else { return XCTFail("expected a quote") }
        XCTAssertEqual(q.source.connectionAccountId, paperAccountId)
        XCTAssertEqual(q.quote.symbol, "AAPL")

        XCTAssertEqual(transport.connects.map(\.url.absoluteString), ["wss://stream.test/stream/market"])

        await stream.close()
    }

    func testASourcesOnlySubscriptionNamesNoAccounts() async throws {
        let connection = FakeConnection()
        let transport = FakeTransport([.connection(connection)])
        let stream = TradersPostStream(
            endpoint: .market, subscriptions: [.quotes(["AAPL"], sources: ["massive"])], options: options(),
            sessions: { try await marketOnlySession() }, transport: transport, clock: ManualClock()
        )
        var iterator = stream.makeAsyncIterator()

        connection.push(hello().replacingOccurrences(of: #""sources":[]"#, with: #""sources":[{"source":"massive","channels":["quotes"]},{"source":"traderspost","channels":["quotes"]}]"#))
        connection.push(quote.replacingOccurrences(of: #""connection_account_id":"5d1a7c93-0b8e-4a26-b7f4-6e3c9d02a148","mode":"paper","broker_slug":"alpaca","platform_broker_slug":"alpaca""#, with: #""source":"massive""#))

        guard case .message(.hello(let hello)) = try await nextEvent(&iterator) else { return XCTFail("expected hello") }
        XCTAssertEqual(hello.sources.map(\.source), ["massive", "traderspost"])

        await until("the subscribe") { connection.sent.count >= 1 }

        let command = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(connection.sent[0].utf8)) as? [String: Any])
        XCTAssertEqual(command["sources"] as? [String], ["massive"])

        guard case .message(.quote(let q)) = try await nextEvent(&iterator) else { return XCTFail("expected a quote") }
        XCTAssertEqual(q.source.source, "massive")
        XCTAssertNil(q.source.connectionAccountId)

        await stream.close()
    }

    func testTheTradingStreamOfASessionWithoutATradingEndpointFailsAtOnceWithAReadableError() async throws {
        let transport = FakeTransport([])
        let stream = TradersPostStream(
            endpoint: .trading, subscriptions: [.ordersAndPositions()], options: options(),
            sessions: { try await marketOnlySession() }, transport: transport, clock: ManualClock()
        )
        var iterator = stream.makeAsyncIterator()

        do {
            _ = try await nextEvent(&iterator)
            XCTFail("expected a failure")
        } catch let error as TradersPostStreamError {
            XCTAssertEqual(error.kind, .noScope)
            XCTAssertTrue(error.message.contains("no trading endpoint"), error.message)
            XCTAssertTrue(error.message.contains("carries quotes only"), error.message)
        }

        XCTAssertTrue(transport.connects.isEmpty, "nothing is connected and nothing is retried")
    }

    // MARK: liveness

    func testItPingsEveryTwentySecondsAndAMessageResetsTheSilence() async throws {
        let connection = FakeConnection()
        let clock = ManualClock()
        let stream = stream(FakeTransport([.connection(connection)]), clock: clock)
        var iterator = stream.makeAsyncIterator()

        connection.push(hello())
        _ = try await nextEvent(&iterator)
        await until("the heartbeat and the renewal sleeping") { clock.sleeping >= 2 }

        await clock.advance(by: 20, repeating: 20)
        await until("a ping") { connection.sent.filter { $0.contains("\"ping\"") }.count == 1 }
        await until("the heartbeat and the renewal sleeping again") { clock.sleeping >= 2 }
        await clock.advance(by: 20, repeating: 20)
        await until("a second ping") { connection.sent.filter { $0.contains("\"ping\"") }.count == 2 }

        await stream.close()
    }

    func testSixtySecondsOfSilenceTakeTheConnectionForDeadAndItIsReplaced() async throws {
        let connection = FakeConnection()
        let clock = ManualClock()
        let stream = stream(FakeTransport([.connection(connection), .connection(FakeConnection())]), clock: clock)
        var iterator = stream.makeAsyncIterator()

        connection.push(hello())
        _ = try await nextEvent(&iterator)

        // Two sleepers while connected: the session renewal (hello says 900 s) and the heartbeat. The heartbeat has parked again whenever
        // advance returns, so the time never runs past a sleeper that does not exist yet. The beats at 20, 40 and 60 s find 20, 40 and
        // 60 s of silence, which is not more than the limit; the one at 80 s does, and the heartbeat ends there.
        await until("the heartbeat and the renewal sleeping") { clock.sleeping >= 2 }
        for _ in 0..<3 { await clock.advance(by: 20, repeating: 20) }
        await clock.advance(by: 20)

        guard case .reconnecting(let reconnect) = try await nextEvent(&iterator) else { return XCTFail("expected reconnecting") }
        if case .silence = reconnect.cause {} else { XCTFail("expected silence, got \(reconnect.cause)") }
        XCTAssertEqual(connection.clientClosedWith, 1000, "the dead connection was closed")

        await stream.close()
    }

    func testTheSessionIsRenewedBeforeItEndsWithTheTicketOfTheEndpointAndRescheduledFromTheAnswer() async throws {
        let connection = FakeConnection()
        let sessions = Sessions()
        let clock = ManualClock()
        let stream = stream(FakeTransport([.connection(connection)]), sessions: sessions, clock: clock)
        var iterator = stream.makeAsyncIterator()

        connection.push(hello(expiresIn: 900))
        _ = try await nextEvent(&iterator)
        await until("the renewal sleep") { clock.sleeping >= 2 }

        // 900 s minus the 180 s before it: nothing yet at 700 s, then the renewal.
        await advanceAlive(clock, connection, by: 700)
        XCTAssertEqual(sessions.opened, 1)
        await advanceAlive(clock, connection, by: 20)
        await until("the reauthorize") { connection.sent.contains { $0.contains("reauthorize") } }

        let command = try XCTUnwrap(connection.sent.last { $0.contains("reauthorize") })
        XCTAssertTrue(command.contains("\"ticket\":\"ticket-2\""), command)
        XCTAssertEqual(sessions.opened, 2)

        let renewed = ISO8601DateFormatter().string(from: clock.now.addingTimeInterval(900))
        connection.push(#"{"type":"reauthorized","ts":"2026-01-02T15:20:00Z","id":"r1","expires_at":"\#(renewed)"}"#)
        guard case .message(.reauthorized) = try await nextEvent(&iterator) else { return XCTFail("expected reauthorized") }

        await stream.close()
    }

    func testAFailedRenewalDoesNotEndTheStream() async throws {
        let connection = FakeConnection()
        let sessions = Sessions()
        let clock = ManualClock()
        let stream = stream(FakeTransport([.connection(connection)]), sessions: sessions, clock: clock)
        var iterator = stream.makeAsyncIterator()

        connection.push(hello(expiresIn: 900))
        _ = try await nextEvent(&iterator)
        await until("the renewal sleep") { clock.sleeping >= 2 }

        sessions.failure = TradersPostError(kind: .server, status: 503, code: nil, message: "later")
        await advanceAlive(clock, connection, by: 730)
        await clock.settle()

        connection.push(quote)
        guard case .message(.quote) = try await nextEvent(&iterator) else { return XCTFail("the stream went on") }

        await stream.close()
    }

    func testASessionShorterThanTheRenewalLeadIsRenewedAtHalfItsLifeAndNotInALoop() async throws {
        let connection = FakeConnection()
        let sessions = Sessions()
        let clock = ManualClock()
        let stream = stream(FakeTransport([.connection(connection)]), sessions: sessions, clock: clock)
        var iterator = stream.makeAsyncIterator()

        connection.push(hello(expiresIn: 100))
        _ = try await nextEvent(&iterator)
        await until("the renewal sleep") { clock.isSleeping(for: 50) || sessions.opened > 1 }
        XCTAssertEqual(sessions.opened, 1)

        await advanceAlive(clock, connection, by: 40)
        XCTAssertEqual(sessions.opened, 1)
        await advanceAlive(clock, connection, by: 20)
        await until("the renewal") { sessions.opened == 2 }

        await stream.close()
    }

    func testAConsumerThatBlocksDeliveryForLongerThanTheSilenceLimitDoesNotMakeTheSocketLookSilent() async throws {
        let connection = FakeConnection()
        let clock = ManualClock()
        var options = self.options()
        options.queueLimit = 1
        let stream = stream(FakeTransport([.connection(connection)]), clock: clock, options: options)
        var iterator = stream.makeAsyncIterator()

        connection.push(hello())
        for _ in 0..<3 { connection.push(quote) }
        await until("the reader to stall") { connection.receives >= 2 && clock.sleeping >= 2 }
        // The frame was taken: let the reader reach the full queue with it, as the other test of a slow consumer does.
        for _ in 0..<20 { await clock.settle() }

        await clock.advance(by: 120, repeating: 20)
        XCTAssertNil(connection.clientClosedWith, "the socket is not silent: nobody reads it")

        for _ in 0..<4 {
            let event = try await nextEvent(&iterator)
            guard case .message = event else { return XCTFail("expected a message, got \(String(describing: event))") }
        }
        XCTAssertNil(connection.clientClosedWith)

        await stream.close()
    }

    // MARK: request volume

    /// The delays of the first reconnects the stream announces, each waited out with the manual clock (no real sleep).
    private func delays(_ steps: [FakeTransport.Step], count: Int, sessions: Sessions = Sessions(), options: StreamOptions? = nil, onConnection: (Int) -> Void = { _ in }) async throws -> [TimeInterval] {
        let clock = ManualClock()
        let stream = stream(FakeTransport(steps), sessions: sessions, clock: clock, options: options)
        var iterator = stream.makeAsyncIterator()
        var found: [TimeInterval] = []

        for index in 0..<count {
            onConnection(index)

            guard case .reconnecting(let reconnect) = try await nextEvent(&iterator) else { XCTFail("expected reconnecting"); break }
            found.append(reconnect.delay)
            await until("the wait") { clock.isSleeping(for: reconnect.delay) }
            await clock.advance(by: reconnect.delay)
        }

        await stream.close()

        return found
    }

    func testNoReconnectIsSoonerThanTheMinimumWhateverTheCloseOrTheServerSays() async throws {
        var options = self.options()
        options.firstBackoff = 0
        options.maxBackoff = 0
        options.jitter = 0

        // A back-off of 0 and a Retry-After of 0 still wait a second.
        let refused = try await delays([.failure(StreamHandshakeFailure(status: 503, retryAfter: 0, message: "busy")), .failure(StreamHandshakeFailure(status: 503, message: "busy"))], count: 2, options: options)
        XCTAssertEqual(refused, [1, 1])

        // A clean close right after connecting, and a goodbye with no wait, also wait.
        let first = FakeConnection(), second = FakeConnection()
        let closed = try await delays([.connection(first), .connection(second)], count: 2, options: options) { index in
            (index == 0 ? first : second).closeFromServer(1000)
        }
        XCTAssertEqual(closed, [1, 1])

        var longer = options
        longer.minReconnectDelay = 5
        let configured = try await delays([.failure(StreamHandshakeFailure(status: 502, message: "bad"))], count: 1, options: longer)
        XCTAssertEqual(configured, [5])
    }

    func testAConnectionThatClosesAtOnceDoesNotStartTheBackoffOverWhateverTheCode() async throws {
        for code in [1000, 4401, 4408] {
            let fresh = (0..<4).map { _ in FakeConnection() }
            let found = try await delays(fresh.map { .connection($0) }, count: 3) { index in fresh[index].closeFromServer(code) }

            XCTAssertEqual(found, [1, 2, 4], "close \(code) right after connecting: the back-off keeps growing")
        }
    }

    func testARetryAfterIsHonoredBeyondThirtySecondsForTheHandshakeAndTheSession() async throws {
        let handshake = try await delays([.failure(StreamHandshakeFailure(status: 429, retryAfter: 120, message: "slow"))], count: 1)
        XCTAssertEqual(handshake, [120])

        let limited = Sessions()
        limited.failure = TradersPostError(kind: .rateLimited, status: 429, code: nil, message: "slow", retryAfter: 90)
        let session = try await delays([], count: 1, sessions: limited)
        XCTAssertEqual(session, [90])

        let absurd = Sessions()
        absurd.failure = TradersPostError(kind: .server, status: 503, code: nil, message: "later", retryAfter: 1_000_000_000)
        let capped = try await delays([], count: 1, sessions: absurd)
        XCTAssertEqual(capped, [3600], "an absurd value parks the stream for an hour at most")
    }

    func testARetryAfterShorterThanTheBackOffDoesNotShortenIt() async throws {
        let busy = FakeTransport.Step.failure(StreamHandshakeFailure(status: 503, retryAfter: 1, message: "busy"))
        let found = try await delays([busy, busy, busy], count: 3)

        XCTAssertEqual(found, [1, 2, 4], "the server can only make the wait longer")
    }

    func testAnErrorThatRetryingCannotFixStopsTheStreamWithoutAskingTheAPIAgain() async throws {
        for (kind, status) in [(TradersPostError.Kind.authentication, 401), (.permission, 403), (.validation, 422), (.notFound, 404), (.conflict, 409), (.badRequest, 400)] {
            let denied = Sessions()
            denied.failure = TradersPostError(kind: kind, status: status, code: nil, message: "no")
            let transport = FakeTransport([])
            let stream = stream(transport, sessions: denied)
            var iterator = stream.makeAsyncIterator()

            do {
                _ = try await nextEvent(&iterator)
                XCTFail("a \(status) must end the stream")
            } catch let error as TradersPostStreamError {
                XCTAssertEqual(error.kind, .session)
                XCTAssertEqual(error.status, status)
            }

            XCTAssertEqual(denied.opened, 1, "\(status): one session request and no more")
            XCTAssertEqual(transport.connects.count, 0)
        }

        for status in [400, 403, 404, 410, 422] {
            let sessions = Sessions()
            let transport = FakeTransport([.failure(StreamHandshakeFailure(status: status, message: "refused"))])
            let stream = stream(transport, sessions: sessions)
            var iterator = stream.makeAsyncIterator()

            do {
                _ = try await nextEvent(&iterator)
                XCTFail("a handshake refused with \(status) must end the stream")
            } catch let error as TradersPostStreamError {
                XCTAssertEqual(error.kind, .session)
            }

            XCTAssertEqual(sessions.opened, 1)
            XCTAssertEqual(transport.connects.count, 1)
        }
    }

    // MARK: handshake refusals

    /// Reads the stream to its end the way an application does: every reconnect is waited for on the manual clock.
    private func readToTheEnd(_ stream: TradersPostStream, _ clock: ManualClock, _ connections: [FakeConnection] = []) async throws -> (reconnects: [StreamReconnect], error: TradersPostStreamError?) {
        var iterator = stream.makeAsyncIterator()
        var reconnects: [StreamReconnect] = []

        do {
            while let event = try await nextEvent(&iterator) {
                if case .reconnecting(let reconnect) = event {
                    reconnects.append(reconnect)
                    await until("the wait before the reconnect") { clock.isSleeping(for: reconnect.delay) }
                    await clock.advance(by: reconnect.delay)
                }

                if case .message(.hello) = event {
                    for connection in connections { connection.closeFromServer(1006) }
                }
            }
        } catch let error as TradersPostStreamError {
            return (reconnects, error)
        }

        return (reconnects, nil)
    }

    func testA401IsRetriedOnceWithANewSessionAndASecondOneInARowEndsTheStream() async throws {
        let sessions = Sessions()
        let clock = ManualClock()
        let transport = FakeTransport([.failure(StreamHandshakeFailure(status: 401, message: "expired")), .failure(StreamHandshakeFailure(status: 401, message: "expired"))])
        let stream = stream(transport, sessions: sessions, clock: clock)

        let (reconnects, error) = try await readToTheEnd(stream, clock)

        XCTAssertEqual(reconnects.count, 1, "the first 401 is retried")
        if case .refused(let status) = reconnects.first?.cause { XCTAssertEqual(status, 401) } else { XCTFail("expected refused") }
        XCTAssertEqual(error?.kind, .session)
        XCTAssertEqual(sessions.opened, 2, "the retry has a session of its own")
        XCTAssertEqual(transport.connects.map(\.ticket), ["ticket-1", "ticket-2"])
    }

    func testTheCountOf401sStartsOverAfterAConnectionThatReachedHello() async throws {
        let sessions = Sessions()
        let clock = ManualClock()
        let connection = FakeConnection()
        connection.push(hello())
        let steps: [FakeTransport.Step] = [
            .failure(StreamHandshakeFailure(status: 401, message: "expired")),
            .connection(connection),
            .failure(StreamHandshakeFailure(status: 401, message: "expired")),
            .failure(StreamHandshakeFailure(status: 401, message: "expired")),
        ]
        let transport = FakeTransport(steps)
        let stream = stream(transport, sessions: sessions, clock: clock)

        let (reconnects, error) = try await readToTheEnd(stream, clock, [connection])

        XCTAssertEqual(reconnects.count, 3, "a 401, the connection that ended, a 401 again: each retried")
        XCTAssertEqual(error?.kind, .session)
        XCTAssertEqual(transport.connects.count, 4)
        XCTAssertEqual(sessions.opened, 4)
    }

    func testOnly408And425And429OfTheOther4xxAreRetriedAndTheRestEndTheStreamAtOnce() async throws {
        for status in [408, 425, 429] {
            let clock = ManualClock()
            let transport = FakeTransport([.failure(StreamHandshakeFailure(status: status, message: "later")), .failure(StreamHandshakeFailure(status: status, message: "later"))])
            let (reconnects, error) = try await readToTheEnd(stream(transport, clock: clock), clock)

            XCTAssertEqual(reconnects.count, 2, "\(status) is retried, again and again")
            XCTAssertEqual(error?.kind, .unavailable, "the script of the fake transport ran out")
            XCTAssertEqual(transport.connects.count, 3)
        }

        for status in [400, 403, 404, 410, 422] {
            let clock = ManualClock()
            let transport = FakeTransport([.failure(StreamHandshakeFailure(status: status, message: "no")), .failure(StreamHandshakeFailure(status: status, message: "no"))])
            let (reconnects, error) = try await readToTheEnd(stream(transport, clock: clock), clock)

            XCTAssertEqual(reconnects.count, 0, "\(status) is not retried")
            XCTAssertEqual(error?.kind, .session)
            XCTAssertEqual(transport.connects.count, 1)
        }
    }

    // MARK: one session for both endpoints

    private func poolOf(_ sessions: Sessions) -> StreamSessionPool {
        StreamSessionPool { try await sessions.open() }
    }

    private func pooled(_ pool: StreamSessionPool, _ endpoint: StreamEndpoint, _ transport: FakeTransport, _ clock: ManualClock) -> TradersPostStream {
        TradersPostStream(
            endpoint: endpoint,
            subscriptions: [endpoint == .market ? .quotes(["AAPL"]) : .ordersAndPositions()],
            options: options(),
            sessions: { try await pool.session(for: endpoint, clock: clock) },
            transport: transport,
            clock: clock
        )
    }

    func testTheMarketAndTheTradingStreamOfOneClientOpenOneSessionAndEachTakesItsTicketOnce() async throws {
        let sessions = Sessions()
        let clock = ManualClock()
        let pool = poolOf(sessions)
        let marketConnection = FakeConnection()
        let tradingConnection = FakeConnection()
        let marketTransport = FakeTransport([.connection(marketConnection)])
        let tradingTransport = FakeTransport([.connection(tradingConnection)])
        let market = pooled(pool, .market, marketTransport, clock)
        let trading = pooled(pool, .trading, tradingTransport, clock)

        marketConnection.push(hello())
        tradingConnection.push(hello())

        // Both read at once: one request is under way when the second stream asks.
        async let marketEvent: StreamEvent? = { var iterator = market.makeAsyncIterator(); return try await iterator.next() }()
        async let tradingEvent: StreamEvent? = { var iterator = trading.makeAsyncIterator(); return try await iterator.next() }()
        _ = try await (marketEvent, tradingEvent)

        XCTAssertEqual(sessions.opened, 1)
        XCTAssertEqual(marketTransport.connects.map(\.ticket), ["ticket-1"])
        XCTAssertEqual(tradingTransport.connects.map(\.ticket), ["trading-ticket-1"])

        await market.close()
        await trading.close()
    }

    func testAReconnectOpensANewSessionAndNeverUsesATicketTwice() async throws {
        let sessions = Sessions()
        let clock = ManualClock()
        let pool = poolOf(sessions)
        let first = FakeConnection()
        let second = FakeConnection()
        let marketTransport = FakeTransport([.connection(first), .connection(second)])
        let tradingConnection = FakeConnection()
        let tradingTransport = FakeTransport([.connection(tradingConnection)])
        let market = pooled(pool, .market, marketTransport, clock)
        let trading = pooled(pool, .trading, tradingTransport, clock)
        var marketIterator = market.makeAsyncIterator()
        var tradingIterator = trading.makeAsyncIterator()

        first.push(hello())
        _ = try await nextEvent(&marketIterator)
        tradingConnection.push(hello())
        _ = try await nextEvent(&tradingIterator)
        XCTAssertEqual(sessions.opened, 1)

        first.closeFromServer(1006)
        guard case .reconnecting(let reconnect) = try await nextEvent(&marketIterator) else { return XCTFail("expected reconnecting") }
        await until("the wait before the reconnect") { clock.isSleeping(for: reconnect.delay) }
        await clock.advance(by: reconnect.delay)
        second.push(hello())
        _ = try await nextEvent(&marketIterator)

        XCTAssertEqual(sessions.opened, 2, "the reconnect has a session of its own")

        let tickets = marketTransport.connects.map(\.ticket) + tradingTransport.connects.map(\.ticket)
        XCTAssertEqual(tickets, ["ticket-1", "ticket-2", "trading-ticket-1"])
        XCTAssertEqual(Set(tickets).count, tickets.count)

        await market.close()
        await trading.close()
    }

    func testASessionIsSharedOnlyWithinTenSecondsAndWhileTheTicketHasMoreThanTenLeft() async throws {
        let clock = ManualClock()

        // Within the window, with a ticket that lives for 59 s: shared.
        var sessions = Sessions()
        var pool = poolOf(sessions)
        _ = try await pool.session(for: .market, clock: clock)
        await clock.advance(by: 10)
        let shared = try await pool.session(for: .trading, clock: clock)
        XCTAssertEqual(sessions.opened, 1)
        XCTAssertEqual(shared.endpoints.trading?.ticket, "trading-ticket-1")

        // After the window: not shared.
        sessions = Sessions()
        pool = poolOf(sessions)
        _ = try await pool.session(for: .market, clock: clock)
        await clock.advance(by: 11)
        _ = try await pool.session(for: .trading, clock: clock)
        XCTAssertEqual(sessions.opened, 2)

        // A ticket with 10 s or less left (the clock is at 15:04:27 now): not shared. With 11 s: shared.
        sessions = Sessions()
        sessions.ticketExpiresAt = "2026-01-02T15:04:37Z"
        pool = poolOf(sessions)
        _ = try await pool.session(for: .market, clock: clock)
        _ = try await pool.session(for: .trading, clock: clock)
        XCTAssertEqual(sessions.opened, 2, "10 s left is not more than 10")

        sessions = Sessions()
        sessions.ticketExpiresAt = "2026-01-02T15:04:38Z"
        pool = poolOf(sessions)
        _ = try await pool.session(for: .market, clock: clock)
        _ = try await pool.session(for: .trading, clock: clock)
        XCTAssertEqual(sessions.opened, 1)
    }

    func testAFailedSessionRequestIsNotRememberedAndTheOtherEndpointAsksAgain() async throws {
        let clock = ManualClock()
        let sessions = Sessions()
        let pool = poolOf(sessions)

        sessions.failure = TradersPostError(kind: .server, status: 503, code: nil, message: "later")

        do {
            _ = try await pool.session(for: .market, clock: clock)
            XCTFail("expected the failure")
        } catch {}

        sessions.failure = nil
        let session = try await pool.session(for: .trading, clock: clock)

        XCTAssertEqual(sessions.opened, 2)
        XCTAssertEqual(session.endpoints.trading?.ticket, "trading-ticket-2")

        let market = try await pool.session(for: .market, clock: clock)
        XCTAssertEqual(sessions.opened, 2, "the market stream takes the ticket the trading stream left")
        XCTAssertEqual(market.endpoints.market?.ticket, "ticket-2")
    }

    func testOneSessionIsOpenedForEachConnectionAndTheRenewalIsNotRepeatedAfterItFails() async throws {
        let connection = FakeConnection()
        let sessions = Sessions()
        let clock = ManualClock()
        let stream = stream(FakeTransport([.connection(connection)]), sessions: sessions, clock: clock)
        var iterator = stream.makeAsyncIterator()

        connection.push(hello(expiresIn: 900))
        _ = try await nextEvent(&iterator)
        XCTAssertEqual(sessions.opened, 1, "one session for the connection")
        await until("the renewal sleep") { clock.sleeping >= 2 }

        sessions.failure = TradersPostError(kind: .server, status: 503, code: nil, message: "later")
        await advanceAlive(clock, connection, by: 730)
        await clock.settle()
        XCTAssertEqual(sessions.opened, 2, "one renewal attempt")

        await advanceAlive(clock, connection, by: 600)
        await clock.settle()
        XCTAssertEqual(sessions.opened, 2, "a failed renewal is not tried again until the next connection")

        await stream.close()
    }

    // MARK: backpressure, close, cancellation

    func testASlowConsumerStopsTheReadingInsteadOfLosingMessages() async throws {
        let connection = FakeConnection()
        var options = self.options()
        options.queueLimit = 2
        let stream = stream(FakeTransport([.connection(connection)]), options: options)
        var iterator = stream.makeAsyncIterator()

        connection.push(hello())
        for _ in 0..<10 { connection.push(quote) }

        // Nobody reads: the reader holds at most the queue and one more event, and takes no more frames from the socket.
        await until("the reader to stall") { connection.receives >= 3 }
        for _ in 0..<500 { await Task.yield() }
        XCTAssertLessThanOrEqual(connection.receives, 4)

        var quotes = 0
        _ = try await nextEvent(&iterator)
        while quotes < 10, let event = try await nextEvent(&iterator) {
            if case .message(.quote) = event { quotes += 1 }
        }
        XCTAssertEqual(quotes, 10, "none was dropped")

        await stream.close()
    }

    func testCloseIsIdempotentClosesTheConnectionAndEndsTheLoop() async throws {
        let connection = FakeConnection()
        let stream = stream(FakeTransport([.connection(connection)]))
        var iterator = stream.makeAsyncIterator()

        connection.push(hello())
        _ = try await nextEvent(&iterator)

        await stream.close()
        await stream.close()

        XCTAssertEqual(connection.clientClosedWith, 1000)
        let end = try await nextEvent(&iterator)
        XCTAssertNil(end)
    }

    func testCancellingTheTaskThatReadsClosesTheConnection() async throws {
        let connection = FakeConnection()
        let stream = stream(FakeTransport([.connection(connection)]))
        connection.push(hello())

        let reader = Task {
            var count = 0
            for try await _ in stream { count += 1 }
            return count
        }

        await until("the hello to be read") { connection.receives >= 1 }
        reader.cancel()
        _ = try await reader.value

        await until("the connection to be closed") { connection.clientClosedWith != nil }
    }

    func testAddingASubscriptionWhileConnectedSendsItAtOnce() async throws {
        let connection = FakeConnection()
        let stream = stream(FakeTransport([.connection(connection)]))
        var iterator = stream.makeAsyncIterator()

        connection.push(hello())
        _ = try await nextEvent(&iterator)
        await until("the first subscribe") { connection.sent.count >= 1 }

        await stream.add(.quotes(["MSFT"], minIntervalMs: 250))

        XCTAssertEqual(connection.sent.count, 2)
        XCTAssertTrue(connection.sent[1].contains("\"min_interval_ms\":250"))
        XCTAssertTrue(connection.sent[1].contains("MSFT"))

        await stream.close()
    }

    // MARK: live changes of the subscriptions

    private func subscribed(_ id: String, _ serverId: String) -> String {
        #"{"type":"subscribed","ts":"2026-01-02T15:04:07Z","id":"\#(id)","subscription_id":"\#(serverId)","channels":["quotes"],"accounts":[],"sources":[],"rejected_symbols":[]}"#
    }

    private func command(_ text: String) throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])
    }

    func testUpdateUnsubscribeAndResyncAddressTheServerSubscriptionOfThisConnection() async throws {
        let connection = FakeConnection()
        let stream = stream(FakeTransport([.connection(connection)]), endpoint: .trading, subscriptions: [.ordersAndPositions(accounts: .only(["a1"]))])
        var iterator = stream.makeAsyncIterator()

        connection.push(hello())
        _ = try await nextEvent(&iterator)
        await until("the subscribe") { connection.sent.count >= 1 }
        connection.push(subscribed("s1", "sub_9"))
        _ = try await nextEvent(&iterator)

        let count = try await stream.resync(account: "a1")
        XCTAssertEqual(count, 1)
        let resync = try command(connection.sent.last!)
        XCTAssertEqual(resync["op"] as? String, "resync")
        XCTAssertEqual(resync["subscription_id"] as? String, "sub_9")
        XCTAssertEqual(resync["connection_account_id"] as? String, "a1")

        try await stream.update(StreamSubscriptionHandle(number: 1), StreamSubscriptionChange(addAccounts: ["a2"], removeAccounts: ["a1"]))
        let modify = try command(connection.sent.last!)
        XCTAssertEqual(modify["op"] as? String, "modify")
        XCTAssertEqual(modify["subscription_id"] as? String, "sub_9")
        XCTAssertEqual(modify["add_accounts"] as? [String], ["a2"])
        XCTAssertEqual(modify["remove_accounts"] as? [String], ["a1"])

        await stream.unsubscribe(StreamSubscriptionHandle(number: 1))
        let unsubscribe = try command(connection.sent.last!)
        XCTAssertEqual(unsubscribe["op"] as? String, "unsubscribe")
        XCTAssertEqual(unsubscribe["subscription_id"] as? String, "sub_9")

        let none = try await stream.resync()
        XCTAssertEqual(none, 0, "nothing is subscribed any more")

        await stream.close()
    }

    func testAnUpdateIsRememberedAndSentAgainAfterAReconnect() async throws {
        let first = FakeConnection()
        let second = FakeConnection()
        let clock = ManualClock()
        let stream = stream(FakeTransport([.connection(first), .connection(second)]), clock: clock)
        var iterator = stream.makeAsyncIterator()

        first.push(hello())
        _ = try await nextEvent(&iterator)
        await until("the subscribe") { first.sent.count >= 1 }
        first.push(subscribed("s1", "sub_1"))
        _ = try await nextEvent(&iterator)

        try await stream.update(StreamSubscriptionHandle(number: 1), StreamSubscriptionChange(addSymbols: ["MSFT"], removeSymbols: ["AAPL"]))
        XCTAssertEqual(try command(first.sent.last!)["add_symbols"] as? [String], ["MSFT"])

        first.closeFromServer(1006)
        _ = try await nextEvent(&iterator)
        await until("the back-off sleep") { clock.isSleeping(for: 1) }
        await clock.advance(by: 1)
        second.push(hello())
        _ = try await nextEvent(&iterator)
        await until("the second subscribe") { second.sent.count >= 1 }

        XCTAssertEqual(try command(second.sent[0])["symbols"] as? [String], ["MSFT"])

        await stream.close()
    }

    func testChangesThatDoNotFitThrowAndTheMarketStreamHasNothingToResync() async throws {
        let connection = FakeConnection()
        let stream = stream(FakeTransport([.connection(connection)]))

        do {
            try await stream.update(StreamSubscriptionHandle(number: 7), StreamSubscriptionChange(addSymbols: ["X"]))
            XCTFail("an unknown subscription")
        } catch let error as TradersPostStreamError {
            XCTAssertEqual(error.kind, .invalidCommand)
        }

        do {
            try await stream.update(StreamSubscriptionHandle(number: 1), StreamSubscriptionChange(addAccounts: ["a1"]))
            XCTFail("accounts of a quotes subscription")
        } catch let error as TradersPostStreamError {
            XCTAssertEqual(error.kind, .invalidCommand)
        }

        do {
            _ = try await stream.resync()
            XCTFail("the market stream has no snapshots")
        } catch let error as TradersPostStreamError {
            XCTAssertEqual(error.kind, .invalidCommand)
        }

        await stream.close()
    }

    func testTrustedCertificatesReadPEMAndDERAndRefuseWhatIsNeither() throws {
        let der = Data([0x30, 0x03, 0x02, 0x01, 0x01])
        let pem = "-----BEGIN CERTIFICATE-----\n\(der.base64EncodedString())\n-----END CERTIFICATE-----\n"

        XCTAssertEqual(try TrustedCertificates(pem: pem + pem).derCertificates, [der, der], "a bundle")
        XCTAssertEqual(try TrustedCertificates(der: [der]).derCertificates, [der])
        XCTAssertThrowsError(try TrustedCertificates(pem: "nothing"))
        XCTAssertThrowsError(try TrustedCertificates(der: [Data("text".utf8)]))
        XCTAssertThrowsError(try TrustedCertificates(der: []))
    }

    // MARK: the gateway

    func testTheGatewayReplacesSchemeHostAndPortOfEachSessionAddressAndKeepsItsPath() async throws {
        let cases: [(gateway: String, expected: String)] = [
            ("ws://127.0.0.1:9000", "ws://127.0.0.1:9000/stream/trading"),
            ("https://relay.internal", "wss://relay.internal/stream/trading"),
            ("http://localhost:8080/", "ws://localhost:8080/stream/trading"),
            ("WSS://Relay.internal:8443", "wss://relay.internal:8443/stream/trading"),
            // A path on the gateway is a prefix of the stream path, as the path of the base URL is for the requests; a trailing slash adds no second one.
            ("https://proxy.example/tp", "wss://proxy.example/tp/stream/trading"),
            ("https://proxy.example/tp/", "wss://proxy.example/tp/stream/trading"),
            ("wss://proxy.example:8443/a/b//", "wss://proxy.example:8443/a/b/stream/trading"),
        ]

        for (gateway, expected) in cases {
            let connection = FakeConnection()
            let transport = FakeTransport([.connection(connection)])
            let stream = TradersPostStream(
                endpoint: .trading, subscriptions: [.orders()], options: options(),
                sessions: { try await Sessions().open() }, transport: transport, clock: ManualClock(), gateway: try StreamGateway(gateway)
            )
            var iterator = stream.makeAsyncIterator()

            connection.push(hello())
            _ = try await nextEvent(&iterator)

            XCTAssertEqual(transport.connects.first?.url.absoluteString, expected, gateway)
            await stream.close()
        }
    }

    func testAGatewayWithAQueryCredentialsOrAnotherSchemeIsRefusedAtOnce() throws {
        for bad in ["wss://relay.internal/ws?a=1", "wss://relay.internal?a=1", "wss://user:pw@relay.internal", "ftp://relay.internal", "relay.internal", "wss://relay.internal#x", ""] {
            XCTAssertThrowsError(try StreamGateway(bad), bad) { error in
                XCTAssertEqual((error as? TradersPostError)?.kind, .configuration)
                XCTAssertTrue((error as? TradersPostError)?.message.contains("is not a ws, wss, http or https address") == true)
            }

            XCTAssertThrowsError(try TradersPostClient(token: "t", gatewayURL: bad), bad)
        }
    }

    func testTheGatewayComesFromTheOptionOnlyAndTheEnvironmentIsNeverRead() throws {
        setenv("TRADERSPOST_GATEWAY_URL", "http://env.internal:7000", 1)
        defer { unsetenv("TRADERSPOST_GATEWAY_URL") }

        XCTAssertNil(try TradersPostClient(token: "t").streamGateway, "the environment variable is ignored")
        XCTAssertEqual(try TradersPostClient(token: "t", gatewayURL: "wss://option.internal").streamGateway?.host, "option.internal")

        setenv("TRADERSPOST_GATEWAY_URL", "ftp://relay.internal/path", 1)
        XCTAssertNoThrow(try TradersPostClient(token: "t"), "a bad value there is not even looked at")
    }

    func testTheReconnectAttemptCountsFromOne() async throws {
        let first = FakeConnection()
        let stream = stream(FakeTransport([.connection(first)]))
        var iterator = stream.makeAsyncIterator()

        first.push(hello())
        _ = try await nextEvent(&iterator)
        first.closeFromServer(1006)

        guard case .reconnecting(let reconnect) = try await nextEvent(&iterator) else { return XCTFail("expected reconnecting") }
        XCTAssertEqual(reconnect.attempt, 1)
        await stream.close()
    }

    func testATransportFailureIsOneReadableLineWithoutTheDumpOfItsUserInfo() async throws {
        let stream = stream(FakeTransport([.custom(FailingConnection())]))
        var iterator = stream.makeAsyncIterator()

        guard case .reconnecting(let reconnect) = try await nextEvent(&iterator), case .failed(let text) = reconnect.cause else { return XCTFail("expected reconnecting after a failure") }
        XCTAssertEqual(text, "Socket is not connected (NSPOSIXErrorDomain 57)")
        XCTAssertFalse(text.contains("UserInfo"))
        await stream.close()
    }

    // MARK: real frames

    func testEveryFrameTheRealGatewaySentDecodesToItsTypeWithTheFactsEverySDKAsserts() throws {
        for frame in try sharedFrames() {
            let message = StreamMessage.decode(frame.text)

            if case let .unknown(unknown) = message { XCTFail("\(frame.name) is unknown: \(unknown.type ?? "?") \(unknown.problem ?? "")") }
            XCTAssertEqual(try canonical(factsOf(message)), try canonical(frame.expect), frame.name)

            // What the facts leave out: the account an order or a position is of.
            if case let .order(update) = message {
                XCTAssertEqual(update.account.mode, .paper, frame.name)
                XCTAssertEqual(update.account.brokerSlug, "alpaca", frame.name)
            }
        }
    }

    func testTheTradingFramesRunThroughAStreamInOrderWithTheirOwnTypes() async throws {
        let connection = FakeConnection()
        let stream = stream(FakeTransport([.connection(connection)]), endpoint: .trading, subscriptions: [.ordersAndPositions()])
        var iterator = stream.makeAsyncIterator()
        let frames = try sharedFrames().filter { $0.endpoint == "trading" }

        for frame in frames { connection.push(frame.text) }

        for frame in frames {
            guard case let .message(message)? = try await nextEvent(&iterator) else { return XCTFail("expected a message for \(frame.name)") }

            XCTAssertEqual(try canonical(factsOf(message)), try canonical(frame.expect), frame.name)
        }

        await stream.close()
    }

    // MARK: messages

    func testOrdersPositionsAndSnapshotsDecodeWithTheModelsOfTheRestAPI() throws {
        let order = #"{"id":"o1","symbol":"AAPL","asset_class":"us_equity","side":"buy","instruction":"buy","type":"limit","status":"new","quantity":"10","filled_quantity":"0","notional":null,"estimated_quantity":null,"limit_price":"190","stop_price":null,"trail_type":null,"trail_price":null,"trail_percent":null,"time_in_force":"day","good_until_date":null,"extended_hours":false,"client_order_id":null,"order_class":"simple","option_type":null,"expiration_date":null,"average_fill_price":null,"fees":null,"fee_currency":null,"reject_reason":null,"parent_order_id":null,"replaces":null,"replaced_by":null,"created_at":"2026-01-02T15:04:07Z","submitted_at":null,"filled_at":null,"expired_at":null,"canceled_at":null,"failed_at":null,"replaced_at":null,"legs":[]}"#
        let account = #""connection_account_id":"c1","mode":"paper","broker_slug":"alpaca","platform_broker_slug":"alpaca""#

        let update = StreamMessage.decode(#"{"type":"order","ts":"2026-01-02T15:04:07Z","subscriptions":["s2"],\#(account),"stream":"orders","seq":4,"event":"partially_filled","data":\#(order),"fill":{"quantity":"3","price":"190"}}"#)
        guard case .order(let o) = update else { return XCTFail("expected an order, got \(update)") }
        XCTAssertEqual(o.seq, 4)
        XCTAssertEqual(o.event, .partiallyFilled)
        XCTAssertEqual(o.order.limitPrice, "190")
        XCTAssertEqual(o.fill?.quantity, "3")

        let position = StreamMessage.decode(#"{"type":"position","ts":"2026-01-02T15:04:07Z","subscriptions":["s2"],\#(account),"stream":"positions","seq":5,"data":{"symbol":"AAPL","side":"short","quantity":"-5","closed":false}}"#)
        guard case .position(let p) = position else { return XCTFail("expected a position, got \(position)") }
        XCTAssertEqual(p.change.quantity, "-5")

        let snapshot = StreamMessage.decode(#"{"type":"snapshot","ts":"2026-01-02T15:04:07Z","subscription_id":"sub_1",\#(account),"stream":"orders","seq":1,"as_of":"2026-01-02T15:04:07Z","reason":"subscribe","part":1,"parts":2,"data":[\#(order)]}"#)
        guard case .snapshot(let s) = snapshot, case .orders(let orders) = s.items else { return XCTFail("expected a snapshot, got \(snapshot)") }
        XCTAssertEqual(s.parts, 2)
        XCTAssertEqual(orders.count, 1)
    }

    // MARK: refused subscriptions

    private func refusal(_ id: String) -> String {
        #"{"type":"error","ts":"2026-01-02T15:04:07Z","id":"\#(id)","code":"validation_failed","message":"None of the symbols is valid."}"#
    }

    func testARefusedSubscriptionWithNoOtherEndsTheStreamAfterTheMessage() async throws {
        let connection = FakeConnection()
        let stream = stream(FakeTransport([.connection(connection)]), subscriptions: [.quotes(["$$$"])])
        var iterator = stream.makeAsyncIterator()

        connection.push(hello())
        _ = try await nextEvent(&iterator)
        connection.push(refusal("s1"))

        guard case .message(.error) = try await nextEvent(&iterator) else { return XCTFail("expected the refusal first") }

        do {
            _ = try await nextEvent(&iterator)
            XCTFail("expected a failure")
        } catch let error as TradersPostStreamError {
            XCTAssertEqual(error.kind, .subscriptionRefused)
            XCTAssertEqual(error.subscription, StreamSubscriptionHandle(number: 1))
            XCTAssertTrue(error.message.contains("None of the symbols is valid."), error.message)
        }
    }

    func testARefusedSubscriptionBesideAPendingOrLiveOneIsAMessage() async throws {
        let connection = FakeConnection()
        let stream = stream(FakeTransport([.connection(connection)]), subscriptions: [.quotes(["$$$"]), .quotes(["AAPL"])])
        var iterator = stream.makeAsyncIterator()

        connection.push(hello())
        _ = try await nextEvent(&iterator)
        connection.push(refusal("s1"))
        connection.push(quote)

        guard case .message(.error) = try await nextEvent(&iterator) else { return XCTFail("expected the refusal") }
        guard case .message(.quote) = try await nextEvent(&iterator) else { return XCTFail("the stream goes on") }

        await stream.close()
    }

    // MARK: token provider

    func testAProviderFailureEndsAStreamThatNeverConnected() async throws {
        let client = try TradersPostClient(tokenProvider: { throw CocoaError(.fileNoSuchFile) }, baseURL: URL(string: "http://127.0.0.1:9")!)
        var iterator = client.stream(.market, subscriptions: [.quotes(["AAPL"])], transport: FakeTransport([])).makeAsyncIterator()

        do {
            _ = try await iterator.next()
            XCTFail("expected a failure")
        } catch let error as TradersPostStreamError {
            XCTAssertEqual(error.kind, .session)
            XCTAssertNotNil((error.underlying as? TradersPostError)?.underlying)
        }
    }

    func testAProviderFailureIsRetriedOnAReconnectAndARenewal() async throws {
        let first = FakeConnection()
        let second = FakeConnection()
        let sessions = Sessions()
        let clock = ManualClock()
        let stream = stream(FakeTransport([.connection(first), .connection(second)]), sessions: sessions, clock: clock)
        var iterator = stream.makeAsyncIterator()

        first.push(hello())
        _ = try await nextEvent(&iterator)
        sessions.failure = TradersPostError.tokenProvider("The token provider failed.")
        first.closeFromServer(1006)

        guard case .reconnecting = try await nextEvent(&iterator) else { return XCTFail("expected reconnecting") }
        await until("the back-off") { clock.sleeping >= 1 }
        await clock.advance(by: 1)

        guard case .reconnecting(let retried) = try await nextEvent(&iterator) else { return XCTFail("the failed provider is retried") }
        XCTAssertEqual((retried.error as? TradersPostError)?.message, "The token provider failed.")
        sessions.failure = nil
        await until("the second back-off") { clock.sleeping >= 1 }
        await clock.advance(by: 2)
        second.push(hello(expiresIn: 900))
        _ = try await nextEvent(&iterator)
        await until("the renewal sleep") { clock.sleeping >= 2 }

        sessions.failure = TradersPostError.tokenProvider("The token provider failed.")
        let before = sessions.opened
        await advanceAlive(clock, second, by: 740)
        await until("a renewal that failed") { sessions.opened > before }
        sessions.failure = nil
        await advanceAlive(clock, second, by: 60)
        await until("the reauthorize") { second.sent.contains { $0.contains("reauthorize") } }

        await stream.close()
    }

    // MARK: encoding

    func testStreamMessagesCanBeEncodedAndReadBack() throws {
        let position = #"{"type":"position","ts":"2026-01-02T15:04:07Z","subscriptions":["s1"],"connection_account_id":"c1","mode":"paper","broker_slug":"alpaca","platform_broker_slug":"alpaca","seq":2,"data":{"symbol":"AAPL","asset_class":"us_equity","side":"long","quantity":"1","closed":false,"average_entry_price":null}}"#

        for text in [hello(), quote, position] {
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            encoder.outputFormatting = [.sortedKeys]
            let first = try encoder.encode(StreamMessage.decode(text))
            let again = try encoder.encode(StreamMessage.decode(String(decoding: first, as: UTF8.self)))

            XCTAssertEqual(String(decoding: first, as: UTF8.self), String(decoding: again, as: UTF8.self))
            XCTAssertTrue(String(decoding: first, as: UTF8.self).contains(#""type":"#))
        }
    }
}

// MARK: the real gateway frames every SDK is tested against

/// One frame of `real-frames.json` (the same file in every SDK, from `contract/real-frames.json`): the frame as the text the gateway sent, its endpoint and the
/// facts every SDK asserts about it.
private struct SharedFrame {
    let name: String
    let endpoint: String
    let text: String
    let expect: [String: Any]
}

private func sharedFrames() throws -> [SharedFrame] {
    let url = try XCTUnwrap(Bundle.module.url(forResource: "real-frames", withExtension: "json"), "real-frames.json is a resource of the test target")
    let document = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
    let entries = try XCTUnwrap(document["frames"] as? [[String: Any]])

    return try entries.map { entry in
        let frame = try XCTUnwrap(entry["frame"])

        return SharedFrame(
            name: try XCTUnwrap(entry["name"] as? String),
            endpoint: try XCTUnwrap(entry["endpoint"] as? String),
            text: String(decoding: try JSONSerialization.data(withJSONObject: frame, options: [.sortedKeys]), as: UTF8.self),
            expect: try XCTUnwrap(entry["expect"] as? [String: Any])
        )
    }
}

private func canonical(_ facts: [String: Any]) throws -> String {
    String(decoding: try JSONSerialization.data(withJSONObject: facts, options: [.sortedKeys]), as: UTF8.self)
}

/// What a message says, in the words of the shared expectations (the wire's names, the same list in every SDK).
private func factsOf(_ message: StreamMessage) -> [String: Any] {
    let null = NSNull()

    switch message {
    case let .hello(hello):
        return ["type": "hello", "heartbeat_interval_ms": hello.heartbeatIntervalMs, "accounts": hello.accounts.count]
    case let .subscribed(subscribed):
        return ["type": "subscribed", "subscription_id": subscribed.subscriptionId]
    case let .snapshot(snapshot):
        var facts: [String: Any] = [
            "type": "snapshot", "stream": snapshot.stream.rawValue, "seq": snapshot.seq, "reason": snapshot.reason.rawValue,
            "part": snapshot.part, "parts": snapshot.parts,
        ]

        switch snapshot.items {
        case let .orders(orders): facts["items"] = orders.count; facts["symbol"] = orders.first?.symbol ?? null
        case let .positions(positions): facts["items"] = positions.count; facts["symbol"] = positions.first?.symbol ?? null
        }

        return facts
    case let .order(update):
        return [
            "type": "order", "event": update.event.rawValue, "seq": update.seq, "id": update.order.id ?? null, "status": update.order.status.rawValue,
            "symbol": update.order.symbol, "quantity": update.order.quantity, "filled_quantity": update.order.filledQuantity,
            "fill_price": update.fill?.price ?? null,
        ]
    case let .position(update):
        return [
            "type": "position", "seq": update.seq, "symbol": update.change.symbol, "side": update.change.side.rawValue, "closed": update.change.closed,
            "quantity": update.change.quantity, "average_entry_price": update.change.averageEntryPrice ?? null,
        ]
    case let .quote(quote):
        return ["type": "quote", "symbol": quote.quote.symbol, "bid": quote.quote.bid ?? null, "ask": quote.quote.ask ?? null, "broker_slug": quote.source.brokerSlug ?? null]
    case let .accountStatus(status):
        return ["type": "account.status", "state": status.state.rawValue, "channel": status.channel.rawValue]
    case let .error(error):
        return ["type": "error", "code": error.code, "message": error.message]
    default:
        return ["type": "unexpected \(message)"]
    }

}
