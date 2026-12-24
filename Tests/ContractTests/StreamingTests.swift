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

    /// Whether a command waits for its turn: nothing else sleeps so briefly. The clock is moved on for it only once it does, however
    /// long a busy machine takes to get there.
    var isPacing: Bool {
        lock.lock()
        defer { lock.unlock() }

        return sleepers.contains { $0.seconds < 0.2 }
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

    /// Whether a frame was ever asked for, so the connection is being read.
    var read: Bool {
        lock.lock()
        defer { lock.unlock() }

        return asked > 0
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

/// A connection whose close takes until it is released, the way a close handshake with a slow peer does.
private final class SlowClose: StreamConnection, @unchecked Sendable {
    private let inner: FakeConnection
    private let gate = AsyncStream<Void>.makeStream()
    private let lock = NSLock()
    private var started = false

    var negotiatedSubprotocol: String? { inner.negotiatedSubprotocol }

    var closing: Bool {
        lock.lock()
        defer { lock.unlock() }

        return started
    }

    init(_ inner: FakeConnection) {
        self.inner = inner
    }

    func receive() async throws -> StreamFrame { try await inner.receive() }
    func send(_ text: String) async throws { try await inner.send(text) }
    func release() { gate.continuation.finish() }

    func close(code: Int, reason: String) async {
        mark()
        for await _ in gate.stream {}
    }

    private func mark() {
        lock.lock()
        started = true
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

private final class IteratorBox: @unchecked Sendable {
    private var iterator: TradersPostStream.Iterator

    init(_ iterator: TradersPostStream.Iterator) {
        self.iterator = iterator
    }

    func next() async throws -> StreamEvent? {
        try await iterator.next()
    }
}

/// A transport of the caller's that ignores cancellation: it connects when it is told to.
private final class LateTransport: StreamTransport, @unchecked Sendable {
    private let connection: FakeConnection
    private let held = Locked<CheckedContinuation<Void, Never>?>(nil)

    init(_ connection: FakeConnection) {
        self.connection = connection
    }

    var waiting: Bool { held.value != nil }

    func open() {
        held.value?.resume()
    }

    func connect(_ request: StreamConnectRequest) async throws -> any StreamConnection {
        await withCheckedContinuation { continuation in held.update { $0 = continuation } }

        return connection
    }
}

private final class Sessions: @unchecked Sendable {
    private let lock = NSLock()
    private(set) var opened = 0
    var failure: (any Error)?
    var expiresIn: TimeInterval = 900
    var subprotocol = "traderspost.v1"
    var ticketExpiresAt = "2026-01-02T15:05:05Z"

    func open() async throws -> StreamingSession {
        let count = bump()

        if let failure { throw failure }

        let json = """
        {"subprotocol":"\(subprotocol)","endpoints":{"market":{"url":"wss://stream.test/stream/market","ticket":"ticket-\(count)","expires_at":"\(ticketExpiresAt)"},"trading":{"url":"wss://stream.test/stream/trading","ticket":"trading-ticket-\(count)","expires_at":"\(ticketExpiresAt)"}},"accounts":[],"limits":{"max_connections":2,"max_subscriptions":25,"max_symbols":100,"max_message_bytes":16384}}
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

    /// Moves the clock only for a command that waits for its turn, one step each time it waits, until `done`.
    private func pace(_ clock: ManualClock, file: StaticString = #filePath, line: UInt = #line, until done: () -> Bool) async {
        await until("a command waiting for its turn", file: file, line: line) {
            done() || clock.isPacing
        }

        while !done(), clock.isPacing {
            await clock.advance(by: 0.125)
            await until("the next command waiting for its turn", file: file, line: line) { done() || clock.isPacing }
        }
    }

    /// Gives whatever still waits for a turn the turn.
    private func drain(_ clock: ManualClock) async {
        await clock.settle()

        for _ in 0..<8 where clock.isPacing {
            await clock.advance(by: 0.125)
            await clock.settle()
        }
    }

    /// Pushes `text` and returns once the reader has handled it and waits for the next.
    private func handle(_ text: String, on connection: FakeConnection) async {
        let before = connection.receives
        connection.push(text)
        await until("the message handled") { connection.receives > before && connection.idle }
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

    func testAnOpenSocketThatNeverSaysHelloDoesNotStartTheBackOffOver() async throws {
        let first = FakeConnection()
        let mute = FakeConnection()
        let clock = ManualClock()
        var limited = options()
        limited.maxAttempts = 1
        let stream = stream(FakeTransport([.connection(first), .connection(mute)]), clock: clock, options: limited)
        var iterator = stream.makeAsyncIterator()

        first.push(hello())
        _ = try await nextEvent(&iterator)
        first.closeFromServer(1006)
        _ = try await nextEvent(&iterator)
        await until("the back-off sleep") { clock.isSleeping(for: 1) }
        await clock.advance(by: 1)

        await until("the second connection read") { mute.idle }
        await advanceAlive(clock, mute, by: 40)
        mute.closeFromServer(1006)

        do {
            let event = try await nextEvent(&iterator)
            XCTFail("expected the stream to give up, got \(String(describing: event))")
        } catch let error as TradersPostStreamError {
            XCTAssertEqual(error.kind, .gaveUp)
        }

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

    func testAGoodbyeCannotParkTheStreamForLongerThanAnHour() async throws {
        let first = FakeConnection()
        let stream = stream(FakeTransport([.connection(first)]), options: options(random: { 0.5 }))
        var iterator = stream.makeAsyncIterator()

        first.push(hello())
        _ = try await nextEvent(&iterator)
        first.push(#"{"type":"goodbye","ts":"2026-01-02T15:04:07Z","reason":"restart","reconnect_after_ms":999999999999}"#)
        _ = try await nextEvent(&iterator)
        first.closeFromServer(4503)

        guard case .reconnecting(let reconnect) = try await nextEvent(&iterator) else { return XCTFail("expected reconnecting") }
        XCTAssertEqual(reconnect.delay, 3600)

        await stream.close()
    }

    func testAHeartbeatOrSilenceLimitThatIsNotMoreThanZeroIsRefusedBeforeConnecting() async throws {
        let changes: [(inout StreamOptions) -> Void] = [
            { $0.pingInterval = 0 }, { $0.pingInterval = -1 }, { $0.silenceTimeout = 0 }, { $0.pingInterval = .nan },
        ]

        for change in changes {
            var refused = options()
            change(&refused)
            let transport = FakeTransport([])
            let stream = stream(transport, options: refused)
            var iterator = stream.makeAsyncIterator()

            do {
                let event = try await nextEvent(&iterator)
                XCTFail("expected a refusal, got \(String(describing: event))")
            } catch let error as TradersPostStreamError {
                XCTAssertEqual(error.kind, .invalidCommand, "\(error)")
            }

            XCTAssertEqual(transport.connects.count, 0)
        }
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

    func testAnIdleCloseWithNothingSubscribedEndsTheStreamAndASubscribeAfterItIsRefused() async throws {
        let connection = FakeConnection()
        let transport = FakeTransport([.connection(connection)])
        let stream = stream(transport, subscriptions: [])
        var iterator = stream.makeAsyncIterator()

        connection.push(hello())
        _ = try await nextEvent(&iterator)
        connection.push(#"{"type":"goodbye","ts":"2026-01-02T15:04:07Z","reason":"idle","reconnect_after_ms":1000}"#)
        _ = try await nextEvent(&iterator)
        connection.closeFromServer(4410)

        guard case .ended(.idle(let reason)) = try await nextEvent(&iterator) else { return XCTFail("expected ended") }
        XCTAssertEqual(reason, "idle")
        await assertSubscribeRefused(stream)
        let end = try await nextEvent(&iterator)
        XCTAssertNil(end)
        XCTAssertEqual(transport.connects.count, 1)
    }

    func testAnIdleCloseReconnectsWhileSomethingIsSubscribed() async throws {
        let first = FakeConnection()
        let second = FakeConnection()
        let transport = FakeTransport([.connection(first), .connection(second)])
        let clock = ManualClock()
        let stream = stream(transport, clock: clock)
        var iterator = stream.makeAsyncIterator()

        first.push(hello())
        _ = try await nextEvent(&iterator)
        first.closeFromServer(4410)

        guard case let .reconnecting(notice) = try await nextEvent(&iterator), case .closed(4410, _) = notice.cause else { return XCTFail("expected a reconnect") }
        await until("the back-off") { clock.isSleeping(for: notice.delay) }
        await clock.advance(by: notice.delay)
        second.push(hello())
        _ = try await nextEvent(&iterator)
        await until("the subscribe again") { second.sent.contains { $0.contains("\"subscribe\"") } }
        await stream.close()
        await assertSubscribeRefused(stream)
    }

    private func assertSubscribeRefused(_ stream: TradersPostStream, file: StaticString = #filePath, line: UInt = #line) async {
        do {
            try await stream.subscribe(.quotes(["MSFT"]))
            XCTFail("a subscribe after the end is refused", file: file, line: line)
        } catch let error as TradersPostStreamError {
            XCTAssertEqual(error.kind, .invalidCommand, file: file, line: line)
        } catch {
            XCTFail("\(error)", file: file, line: line)
        }
    }

    func testASessionRequestThatTimedOutAtTheServerIsAskedForAgain() async throws {
        let sessions = Sessions()
        sessions.failure = TradersPostError(kind: .other, status: 408, message: "Request Timeout")
        let stream = stream(FakeTransport([]), sessions: sessions)
        var iterator = stream.makeAsyncIterator()

        guard case .reconnecting = try await nextEvent(&iterator) else { return XCTFail("expected a retry") }
        await stream.close()
    }

    func testASessionAnswerThatCannotBeReadIsAskedForAgain() async throws {
        let sessions = Sessions()
        sessions.failure = TradersPostError(kind: .decoding, status: 200, message: "The answer could not be read")
        let stream = stream(FakeTransport([]), sessions: sessions)
        var iterator = stream.makeAsyncIterator()

        guard case .reconnecting = try await nextEvent(&iterator) else { return XCTFail("expected a retry") }
        await stream.close()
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
        // The reader stamps the end of a delivery after the consumer has the event: were the time moved first, that stamp would carry
        // the later time, the beat at 80 s would find less than 60 s of silence, and no other would follow.
        await until("the reader waiting again") { connection.idle }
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

    /// The gateway closes a connection at its end and the reconnect takes over: a time that says nothing schedules no renewal.
    func testAnEndThatIsNotInTheFutureSchedulesNoRenewal() async throws {
        let connection = FakeConnection()
        let sessions = Sessions()
        let clock = ManualClock()
        let stream = stream(FakeTransport([.connection(connection)]), sessions: sessions, clock: clock)
        var iterator = stream.makeAsyncIterator()

        connection.push(hello(expiresIn: -5))
        _ = try await nextEvent(&iterator)
        await clock.settle()
        await advanceAlive(clock, connection, by: 60)
        await clock.settle()
        XCTAssertEqual(sessions.opened, 1, "no session request for an end that has passed")

        connection.push(#"{"type":"reauthorized","ts":"2026-01-02T15:20:00Z","id":"r1","expires_at":"2001-01-01T00:00:00Z"}"#)
        _ = try await nextEvent(&iterator)
        await clock.settle()
        await advanceAlive(clock, connection, by: 60)
        await clock.settle()
        XCTAssertEqual(sessions.opened, 1)

        await stream.close()
    }

    func testAHelloWithoutAReadableEndIsStillAHelloAndSchedulesNoRenewal() async throws {
        for broken in ["", #""expires_at":"soon","#, #""expires_at":null,"#] {
            let connection = FakeConnection()
            let sessions = Sessions()
            let clock = ManualClock()
            let stream = stream(FakeTransport([.connection(connection)]), sessions: sessions, clock: clock)
            var iterator = stream.makeAsyncIterator()

            connection.push(hello().replacingOccurrences(of: #""expires_at":"[^"]*","#, with: broken, options: .regularExpression))
            guard case .message(.hello) = try await nextEvent(&iterator) else {
                XCTFail("not read as a hello: \(broken)")
                await stream.close()
                continue
            }
            await until("the subscribe") { connection.sent.count >= 1 }
            await clock.settle()
            await advanceAlive(clock, connection, by: 60)
            await clock.settle()
            XCTAssertEqual(sessions.opened, 1)

            await stream.close()
        }
    }

    func testAMessageDoesNotQuoteTheSessionAnswer() async throws {
        let sessions = Sessions()
        sessions.subprotocol = "SECRET-1"
        var iterator = stream(FakeTransport([.connection(FakeConnection())]), sessions: sessions).makeAsyncIterator()

        do {
            while try await iterator.next() != nil {}
            XCTFail("a gateway that speaks another subprotocol was taken")
        } catch let error as TradersPostStreamError {
            XCTAssertEqual(error.kind, .unavailable)
            XCTAssertFalse("\(error)".contains("SECRET-1"), "\(error)")
        }
    }

    func testADeadConnectionIsFoundAtTheSilenceLimitHoweverRarelyItIsPinged() async throws {
        let connection = FakeConnection()
        let clock = ManualClock()
        var options = self.options()
        options.pingInterval = 500
        options.silenceTimeout = 30
        let stream = stream(FakeTransport([.connection(connection)]), clock: clock, options: options)
        var iterator = stream.makeAsyncIterator()

        connection.push(hello())
        _ = try await nextEvent(&iterator)
        await until("the reader and the heartbeat") { connection.idle && clock.sleeping >= 2 }
        await clock.advance(by: 45, repeating: 30)
        // Not `repeating`: the check at 60 seconds is the last, and the back-off that follows must not be run through.
        await clock.advance(by: 15.5)
        await until("the silence was noticed") { clock.isSleeping(for: 1) }

        await stream.close()
    }

    func testAPingStillFollowsItsOwnIntervalWhenTheSilenceLimitIsShorter() async throws {
        let connection = FakeConnection()
        let clock = ManualClock()
        var options = self.options()
        options.pingInterval = 60
        options.silenceTimeout = 30
        let stream = stream(FakeTransport([.connection(connection)]), clock: clock, options: options)
        var iterator = stream.makeAsyncIterator()

        connection.push(hello())
        _ = try await nextEvent(&iterator)
        await until("the reader and the heartbeat") { connection.sent.count >= 1 && connection.idle && clock.sleeping >= 2 }

        // The heartbeat looks for silence every 30 seconds; only every second look is a ping.
        for pings in [0, 1] {
            await clock.advance(by: 29)
            let before = connection.receives
            connection.push(#"{"type":"pong","id":"p"}"#)
            await until("the pong handled") { connection.receives > before && connection.idle }
            await clock.advance(by: 1, repeating: 30)
            await until("the next look") { clock.isSleeping(for: 30) }
            await until("its ping") { connection.sent.filter { $0.contains(#""op":"ping""#) }.count >= pings }
            XCTAssertEqual(connection.sent.filter { $0.contains(#""op":"ping""#) }.count, pings)
        }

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
        await until("the reader to wait for the consumer") { stream.runner.queue.isHoldingAProducer && clock.sleeping >= 2 }

        await clock.advance(by: 120, repeating: 20)
        XCTAssertNil(connection.clientClosedWith, "the socket is not silent: nobody reads it")

        for _ in 0..<4 {
            let event = try await nextEvent(&iterator)
            guard case .message = event else { return XCTFail("expected a message, got \(String(describing: event))") }
        }
        XCTAssertNil(connection.clientClosedWith)

        await stream.close()
    }

    func testAFrameNestedFarDeeperThanAnyMessageDoesNotEndTheStream() async throws {
        let connection = FakeConnection()
        let stream = stream(FakeTransport([.connection(connection)]))
        var iterator = stream.makeAsyncIterator()

        connection.push(hello())

        for depth in [100, 500, 200_000] {
            connection.push(#"{"type":"new.thing","data":"# + String(repeating: #"{"a":"#, count: depth) + "1" + String(repeating: "}", count: depth) + "}")
        }

        connection.push(quote)
        var unknown = 0

        while true {
            guard case let .message(message) = try await nextEvent(&iterator) else { return XCTFail("the stream went on") }

            if case .quote = message { break }
            if case .unknown = message { unknown += 1 }
        }

        XCTAssertEqual(unknown, 3)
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

    func testARefusedHandshakeCarriesItsStatus() async throws {
        let stream = stream(FakeTransport([.failure(StreamHandshakeFailure(status: 403, message: "Forbidden"))]))

        let (_, error) = try await readToTheEnd(stream, ManualClock())

        XCTAssertEqual(error?.kind, .session)
        XCTAssertEqual(error?.status, 403)
        XCTAssertNil(error?.code)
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
        await until("the renewal attempt") { sessions.opened >= 2 }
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

        try await stream.add(.quotes(["MSFT"], minIntervalMs: 250))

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

    /// A market stream of AAPL, subscribed as `sub_1`, on the first of two connections.
    private func liveQuotes() async throws -> (TradersPostStream, TradersPostStream.Iterator, FakeConnection, FakeConnection, ManualClock) {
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

        return (stream, iterator, first, second, clock)
    }

    private func reconnect(_ iterator: inout TradersPostStream.Iterator, _ first: FakeConnection, _ second: FakeConnection, _ clock: ManualClock) async throws {
        first.closeFromServer(1006)
        _ = try await nextEvent(&iterator)
        await until("the back-off sleep") { clock.isSleeping(for: 1) }
        await clock.advance(by: 1)
        second.push(hello())
        _ = try await nextEvent(&iterator)
        await until("the second connection read") { second.idle }
    }

    func testClosingDoesNotWaitForTheSessionOfARenewalThatIsNotAnswered() async throws {
        let connection = FakeConnection()
        let clock = ManualClock()
        let sessions = Sessions()
        let asked = Locked(0)
        let live = TradersPostStream(
            endpoint: .market, subscriptions: [.quotes(["AAPL"])], options: options(),
            sessions: {
                if asked.update({ value -> Int in value += 1; return value }) > 1 {
                    // Never answers, and does not notice that it is cancelled.
                    await Task.detached { try? await Task.sleep(nanoseconds: 3_600_000_000_000) }.value
                }

                return try await sessions.open()
            },
            transport: FakeTransport([.connection(connection)]), clock: clock)
        var iterator = live.makeAsyncIterator()

        connection.push(hello(expiresIn: 900))
        _ = try await nextEvent(&iterator)
        await until("the renewal sleep") { clock.isSleeping(for: 720) }
        await advanceAlive(clock, connection, by: 720)
        await until("the renewal session request") { asked.value == 2 }

        let closed = expectation(description: "closed")
        Task { await live.close(); closed.fulfill() }
        await fulfillment(of: [closed], timeout: 10)
    }

    func testAnAccountIdIsSentInLowerCaseWhereverItIsGiven() async throws {
        let one = UUID()
        let two = UUID()
        let connection = FakeConnection()
        let live = stream(FakeTransport([.connection(connection)]), endpoint: .trading, subscriptions: [.ordersAndPositions(accounts: .only([one.uuidString]))])
        var iterator = live.makeAsyncIterator()

        connection.push(hello())
        _ = try await nextEvent(&iterator)
        await until("the subscribe") { connection.sent.count >= 1 }
        connection.push(subscribed("s1", "sub_1"))
        _ = try await nextEvent(&iterator)

        try await live.update(StreamSubscriptionHandle(number: 1), StreamSubscriptionChange(addAccounts: [two.uuidString]))
        try await live.update(StreamSubscriptionHandle(number: 1), StreamSubscriptionChange(removeAccounts: [one.uuidString]))
        _ = try await live.resync(account: two.uuidString)
        _ = try await live.subscribe(.orders(accounts: .only([two.uuidString])))

        let sent = try connection.sent.map { try command($0) }
        guard sent.count == 5 else {
            await live.close()

            return XCTFail("\(sent)")
        }

        XCTAssertEqual(sent[0]["accounts"] as? [String], [one.uuidString.lowercased()])
        XCTAssertEqual(sent[1]["add_accounts"] as? [String], [two.uuidString.lowercased()])
        XCTAssertEqual(sent[2]["remove_accounts"] as? [String], [one.uuidString.lowercased()])
        XCTAssertEqual(sent[3]["connection_account_id"] as? String, two.uuidString.lowercased())
        XCTAssertEqual(sent[4]["accounts"] as? [String], [two.uuidString.lowercased()])
        await live.close()
    }

    func testAnUpdateOfARefusedSubscriptionSubscribesAgainAndASecondRefusalCounts() async throws {
        let connection = FakeConnection()
        let live = stream(FakeTransport([.connection(connection)]), subscriptions: [.quotes(["AAPL"]), .quotes(["$$$"])])
        var iterator = live.makeAsyncIterator()

        connection.push(hello())
        _ = try await nextEvent(&iterator)
        await until("the subscribes") { connection.sent.count >= 2 }
        connection.push(subscribed("s1", "sub_1"))
        _ = try await nextEvent(&iterator)
        connection.push(refusal("s2"))
        _ = try await nextEvent(&iterator)

        try await live.update(StreamSubscriptionHandle(number: 2), StreamSubscriptionChange(addSymbols: ["MSFT"], removeSymbols: ["$$$"]))

        guard connection.sent.count == 3 else {
            await live.close()

            return XCTFail("nothing was sent for the refused subscription")
        }

        XCTAssertEqual(try command(connection.sent[2])["op"] as? String, "subscribe")

        // Refused again, and now alone: the stream ends.
        await live.unsubscribe(StreamSubscriptionHandle(number: 1))
        connection.push(refusal("s2"))
        _ = try await nextEvent(&iterator)

        await assertEnds(live, iterator, with: .subscriptionRefused)
    }

    /// Fails, instead of hanging, when the stream does not end.
    private func assertEnds(_ live: TradersPostStream, _ iterator: TradersPostStream.Iterator, with kind: TradersPostStreamError.Kind, file: StaticString = #filePath, line: UInt = #line) async {
        let ended = Locked<TradersPostStreamError.Kind??>(nil)
        let box = IteratorBox(iterator)
        let reader = Task {
            do {
                while try await box.next() != nil {}
                ended.update { $0 = .some(nil) }
            } catch {
                ended.update { $0 = .some((error as? TradersPostStreamError)?.kind) }
            }
        }

        await until("the stream to end", file: file, line: line) { ended.value != nil }
        XCTAssertEqual(ended.value ?? nil, kind, file: file, line: line)
        await live.close()
        await reader.value
    }

    func testAnUpdateMadeBeforeTheRefusalArrivesIsSentAgain() async throws {
        let connection = FakeConnection()
        let live = stream(FakeTransport([.connection(connection)]), subscriptions: [.quotes(["$$$"])])
        var iterator = live.makeAsyncIterator()

        connection.push(hello())
        _ = try await nextEvent(&iterator)
        await until("the subscribe") { connection.sent.count == 1 }

        try await live.update(StreamSubscriptionHandle(number: 1), StreamSubscriptionChange(addSymbols: ["MSFT"], removeSymbols: ["$$$"]))
        connection.push(refusal("s1"))
        await until("the corrected subscribe") { connection.sent.count == 2 }

        guard connection.sent.count == 2 else { return await live.close() }

        XCTAssertEqual(try command(connection.sent[1])["symbols"] as? [String], ["MSFT"])

        // The corrected one refused too: nothing changed since, so the stream ends.
        connection.push(refusal("s1"))
        await assertEnds(live, iterator, with: .subscriptionRefused)
    }

    func testEverySubscriptionIsAcceptedWhenThereAreMoreThanTheGatewayTakesAtOnce() async throws {
        let connection = FakeConnection()
        let clock = ManualClock()
        let live = stream(FakeTransport([.connection(connection)]), clock: clock, subscriptions: (1...25).map { .quotes(["S\($0)"]) })
        let reader = Task { for try await _ in live {} }

        connection.push(hello())
        await until("the first subscribes") { connection.sent.count >= 15 }
        await clock.settle()

        // The gateway takes 20 commands at once and then 10 a second: fewer go at once, and those are accepted.
        let atOnce = connection.sent.count
        XCTAssertEqual(atOnce, 15)
        for number in 1...15 { connection.push(subscribed("s\(number)", "sub_\(number)")) }

        await pace(clock) { connection.sent.count >= 25 }

        let later = try connection.sent.dropFirst(atOnce).map { try command($0)["id"] as? String }
        XCTAssertEqual((16...25).filter { !later.contains("s\($0)") }, [], "refused for coming too fast and never asked for again")

        // A limit of the plan is not this one: it is told, and not asked for again.
        let count = connection.sent.count
        await handle(#"{"type":"error","ts":"2026-01-02T15:04:07Z","id":"s25","code":"limit_exceeded","message":"Too many subscriptions."}"#, on: connection)
        await drain(clock)

        XCTAssertFalse(connection.sent.dropFirst(count).contains { $0.contains("\"s25\"") })
        await live.close()
        _ = try? await reader.value
    }

    func testMessagesAreDeliveredWhileCommandsWaitForATurn() async throws {
        let connection = FakeConnection()
        let clock = ManualClock()
        let live = stream(FakeTransport([.connection(connection)]), clock: clock, subscriptions: (1...100).map { .quotes(["S\($0)"]) })
        let got = Locked(0)
        let reader = Task {
            for try await event in live {
                if case .message(.quote) = event { got.update { $0 += 1 } }
            }
        }

        connection.push(hello())
        await until("the first subscribes") { connection.sent.count >= 15 }
        await until("the wait for a turn") { clock.isPacing }
        for _ in 0..<100 { connection.push(quote) }
        await until("every quote, with the clock standing still") { got.value == 100 }
        XCTAssertEqual(connection.sent.count, 15, "85 subscribes still wait")
        await live.close()
        _ = try? await reader.value
    }

    /// The ids of the commands count up as the changes are recorded, so they must be written in that order. Threads must collide for
    /// this to show, so it is tried on many streams, each with fewer changes than go at once.
    func testChangesMadeAtTheSameTimeReachTheGatewayInTheOrderTheyWereRecorded() async throws {
        for round in 0..<200 {
            let (live, _, connection, _, _) = try await liveQuotes()
            let handle = StreamSubscriptionHandle(number: 1)
            let updates = (0..<12).map { number in
                Task.detached { try await live.update(handle, StreamSubscriptionChange(addSymbols: ["S\(number)"])) }
            }

            for update in updates { try await update.value }

            let ids = try connection.sent.dropFirst().map { try command($0) }
                .filter { $0["op"] as? String == "modify" }
                .compactMap { ($0["id"] as? String).flatMap { Int($0.dropFirst()) } }
            await live.close()

            guard ids == ids.sorted(), ids.count == 12 else {
                return XCTFail("round \(round): written as \(ids)")
            }
        }
    }

    func testASymbolAddedAfterAnEmptiedSubscriptionLetItsTurnPassSubscribesIt() async throws {
        let connection = FakeConnection()
        let clock = ManualClock()
        let live = stream(FakeTransport([.connection(connection)]), clock: clock, subscriptions: (1...18).map { .quotes(["S\($0)"]) })
        let reader = Task { for try await _ in live {} }
        let handle = StreamSubscriptionHandle(number: 17)

        connection.push(hello())
        await until("the first subscribes") { connection.sent.count >= 15 }
        await until("the wait for a turn") { clock.isPacing }
        try await live.update(handle, StreamSubscriptionChange(removeSymbols: ["S17"]))
        // 16 takes its turn, 17 has nothing to write when its own comes, and 18 takes that turn: its command says that 17 was passed.
        await clock.advance(by: 0.125)
        await until("16") { connection.sent.count >= 16 }
        await until("the wait for 17's turn") { clock.isPacing }
        await clock.advance(by: 0.125)
        await until("18") { connection.sent.count >= 17 }

        let adding = Task { try await live.update(handle, StreamSubscriptionChange(addSymbols: ["MSFT"])) }
        await pace(clock) { connection.sent.count >= 18 }
        try await adding.value

        let sent = try connection.sent.map { try command($0) }
        XCTAssertEqual(sent.map { $0["id"] as? String }, (Array(1...16) + [18, 17]).map { "s\($0)" })
        XCTAssertEqual(sent.last?["symbols"] as? [String], ["MSFT"])
        await live.close()
        _ = try? await reader.value
    }

    func testClosingClosesTheSocketOfACommandThatIsStillBeingWritten() async throws {
        /// A send the peer does not take: it ends only when the socket closes.
        final class Stuck: StreamConnection, @unchecked Sendable {
            let inner = FakeConnection()
            let gate = Latch()
            let entered = Latch()

            var negotiatedSubprotocol: String? { inner.negotiatedSubprotocol }
            func receive() async throws -> StreamFrame { try await inner.receive() }

            func send(_ text: String) async throws {
                entered.raise()
                await gate.wait()
                throw URLError(.networkConnectionLost)
            }

            func close(code: Int, reason: String) async {
                gate.raise()
                await inner.close(code: code, reason: reason)
            }
        }

        let connection = Stuck()
        let live = stream(FakeTransport([.custom(connection)]))
        let reader = Task { for try await _ in live {} }

        connection.inner.push(hello())
        await connection.entered.wait()
        let done = Locked(false)
        let closing = Task {
            await live.close()
            done.update { $0 = true }
        }
        await until("close to return") { done.value }
        XCTAssertEqual(connection.inner.clientClosedWith, 1000)
        connection.gate.raise()
        await closing.value
        _ = try? await reader.value
    }

    func testClosingEndsTheWaitForATurn() async throws {
        let connection = FakeConnection()
        let clock = ManualClock()
        let live = stream(FakeTransport([.connection(connection)]), clock: clock, subscriptions: (1...15).map { .quotes(["S\($0)"]) })
        let reader = Task { for try await _ in live {} }

        connection.push(hello())
        await until("the first subscribes") { connection.sent.count >= 15 }
        await clock.settle()

        let done = Locked(false)
        let adding = Task {
            _ = try await live.subscribe(.quotes(["MORE"]))
            done.update { $0 = true }
        }
        await until("the caller's command waiting for a turn") { clock.isPacing }
        XCTAssertEqual(connection.sent.count, 15, "the caller's command waits its turn too")

        await live.close()
        await until("the wait to end") { done.value }
        _ = try await adding.value
        _ = try? await reader.value
        XCTAssertEqual(connection.sent.count, 15)
    }

    func testASubscriptionStillWaitingIsNarrowedByAnAccessChange() async throws {
        let connection = FakeConnection()
        let clock = ManualClock()
        let account = "5d1a7c93-0b8e-4a26-b7f4-6e3c9d02a148"
        let other = "6e2b8da4-1c9f-4b37-8a05-7f4dae13b259"
        let live = stream(FakeTransport([.connection(connection)]), clock: clock, endpoint: .trading, subscriptions: (1...16).map { _ in .orders(accounts: .only([account, other])) })
        let reader = Task { for try await _ in live {} }

        connection.push(helloListing([account, other]))
        await until("the first subscribes") { connection.sent.count >= 15 }
        await until("the wait for a turn") { clock.isPacing }
        await handle(accessChanged(removed: [account]), on: connection)
        await clock.advance(by: 1)
        await until("the last subscribe") { connection.sent.count >= 16 }
        XCTAssertEqual(try command(connection.sent[15])["accounts"] as? [String], [other])
        await live.close()
        _ = try? await reader.value
    }

    /// The gateway's allowance: 20 commands at once, then 10 a second; a `ping` is free.
    private struct Allowance {
        var tokens = 20.0
        var at: Date
        var seen = 0
        var refused: [String] = []
        var written: [String] = []
    }

    /// Runs the clock until `done`, answering what arrives as a gateway that enforces its limits does.
    private func serve(_ connection: FakeConnection, _ clock: ManualClock, _ allowance: inout Allowance, file: StaticString = #filePath, line: UInt = #line, until done: (Allowance) -> Bool) async throws {
        let deadline = Date().addingTimeInterval(60)

        while Date() < deadline {
            await clock.settle()

            for text in connection.sent.dropFirst(allowance.seen) {
                allowance.seen += 1
                let sent = try command(text)
                guard let op = sent["op"] as? String, op != "ping", let id = sent["id"] as? String else { continue }

                allowance.tokens = min(20, allowance.tokens + clock.now.timeIntervalSince(allowance.at) * 10)
                allowance.at = clock.now

                guard allowance.tokens >= 1 else {
                    allowance.refused.append(id)
                    connection.push(refusal(id, "limit_exceeded"))
                    continue
                }

                allowance.tokens -= 1
                allowance.written.append(op)

                if op == "subscribe" { connection.push(subscribed(id, "sub_\(id.dropFirst())")) }
            }

            if done(allowance) { return }

            if clock.isPacing { await clock.advance(by: 0.125) }
        }

        XCTFail("the gateway did not get what was expected: \(allowance.written.count) commands", file: file, line: line)
    }

    func testAHundredSubscriptionsAndEighteenWithdrawnAtOnceStayUnderTheGatewaysLimits() async throws {
        let connection = FakeConnection()
        let clock = ManualClock()
        let live = stream(FakeTransport([.connection(connection)]), clock: clock, subscriptions: (1...100).map { .quotes(["S\($0)"]) })
        let reader = Task { for try await _ in live {} }
        var allowance = Allowance(at: clock.now)
        let start = clock.now

        connection.push(hello())
        try await serve(connection, clock, &allowance) { $0.written.count == 100 }
        XCTAssertLessThan(clock.now.timeIntervalSince(start), 15)

        let withdrawing = (1...18).map { number in Task { await live.unsubscribe(StreamSubscriptionHandle(number: number)) } }
        try await serve(connection, clock, &allowance) { $0.written.count == 118 }

        for task in withdrawing { await task.value }

        XCTAssertEqual(allowance.written.filter { $0 == "unsubscribe" }.count, 18)
        XCTAssertEqual(allowance.refused, [])
        await live.close()
        _ = try? await reader.value
    }

    func testAReconnectAsksForTwentyFiveUnderTheGatewaysLimitsAndOneWithdrawnWhileWaitingNeedsNoCommand() async throws {
        let first = FakeConnection()
        let second = FakeConnection()
        let clock = ManualClock()
        let live = stream(FakeTransport([.connection(first), .connection(second)]), clock: clock, subscriptions: (1...25).map { .quotes(["S\($0)"]) })
        let reader = Task { for try await _ in live {} }
        var allowance = Allowance(at: clock.now)

        first.push(hello())
        try await serve(first, clock, &allowance) { $0.written.count == 25 }
        first.closeFromServer(1012)

        await until("the back-off sleep") { clock.isSleeping(for: 1) }
        await clock.advance(by: 1)
        await until("the second connect") { second.read }

        allowance = Allowance(at: clock.now)
        second.push(hello())
        await until("the first of them") { second.sent.count >= 15 }
        await live.unsubscribe(StreamSubscriptionHandle(number: 25))
        try await serve(second, clock, &allowance) { $0.written.count == 24 }

        await drain(clock)

        XCTAssertFalse(second.sent.contains { $0.contains("\"s25\"") })
        XCTAssertEqual(allowance.refused, [])
        await live.close()
        _ = try? await reader.value
    }

    func testAReauthorizeGoesAheadOfTheSubscriptionsThatWait() async throws {
        let connection = FakeConnection()
        let clock = ManualClock()
        let live = stream(FakeTransport([.connection(connection)]), clock: clock, subscriptions: (1...400).map { .quotes(["S\($0)"]) })
        let reader = Task { for try await _ in live {} }
        var allowance = Allowance(at: clock.now)

        // Renewed after 10 seconds, about the 95th of the 400: behind the others it would not be written before the last of them. A busy
        // machine is late with the renewal by some commands, never by 300.
        connection.push(hello(expiresIn: 20))
        await until("the renewal's sleep") { clock.isSleeping(for: 10) }
        try await serve(connection, clock, &allowance) { $0.written.filter { $0 == "subscribe" }.count == 400 }

        XCTAssertTrue(allowance.written.contains("reauthorize"))
        XCTAssertEqual(allowance.refused, [])
        await live.close()
        _ = try? await reader.value
    }

    func testAConnectionThatOpensAfterCloseIsClosed() async throws {
        let connection = FakeConnection()
        let transport = LateTransport(connection)
        let sessions = Sessions()
        let live = TradersPostStream(endpoint: .market, subscriptions: [.quotes(["AAPL"])], sessions: { try await sessions.open() }, transport: transport, clock: ManualClock())
        let reader = Task { for try await _ in live {} }

        await until("the connect") { transport.waiting }
        await live.close()
        transport.open()

        await until("the close of the late connection") { connection.clientClosedWith != nil }
        _ = try? await reader.value
    }

    // MARK: access.changed

    private func account(_ id: String, _ mode: String = "live") -> String {
        #"{"connection_account_id":"\#(id)","mode":"\#(mode)","broker_slug":"alpaca","platform_broker_slug":"alpaca","channels":["quotes"]}"#
    }

    private func helloListing(_ ids: [String]) -> String {
        let accounts = ids.map { account($0) }.joined(separator: ",")

        return hello().replacingOccurrences(of: #""accounts":[]"#, with: #""accounts":[\#(accounts)]"#)
    }

    private func accessChanged(removed: [String] = [], added: [String] = [], mode: String = "live") -> String {
        let gone = removed.map { #"{"connection_account_id":"\#($0)","mode":"\#(mode)","reason":"disconnected"}"# }.joined(separator: ",")
        let came = added.map { account($0) }.joined(separator: ",")

        return #"{"type":"access.changed","ts":"2026-01-02T15:04:07Z","added":[\#(came)],"removed":[\#(gone)],"grant_version":2}"#
    }

    /// A market stream of `subscriptions` on two connections, the first after a `hello` with `accounts` and every `subscribe` answered.
    private func granted(_ subscriptions: [StreamSubscription], accounts: [String], answered: Bool = true) async throws -> (TradersPostStream, TradersPostStream.Iterator, FakeConnection, FakeConnection, ManualClock) {
        let first = FakeConnection()
        let second = FakeConnection()
        let clock = ManualClock()
        let stream = stream(FakeTransport([.connection(first), .connection(second)]), clock: clock, subscriptions: subscriptions)
        var iterator = stream.makeAsyncIterator()

        first.push(helloListing(accounts))
        _ = try await nextEvent(&iterator)
        await until("the subscribes") { first.sent.count >= subscriptions.count }

        if answered {
            for number in 1...subscriptions.count {
                first.push(subscribed("s\(number)", "sub_\(number)"))
                _ = try await nextEvent(&iterator)
            }
        }

        return (stream, iterator, first, second, clock)
    }

    /// The `subscribe`s the second connection was sent after a `hello` with `accounts`.
    private func replayed(_ iterator: inout TradersPostStream.Iterator, _ first: FakeConnection, _ second: FakeConnection, _ clock: ManualClock, accounts: [String], count: Int) async throws -> [[String: Any]] {
        first.closeFromServer(1006)
        _ = try await nextEvent(&iterator)
        await until("the back-off sleep") { clock.isSleeping(for: 1) }
        await clock.advance(by: 1)
        second.push(helloListing(accounts))
        _ = try await nextEvent(&iterator)
        await until("the replay") { second.idle && second.sent.count >= count }

        return try second.sent.map { try command($0) }
    }

    func testARemovedAccountIsNotAskedForAgainAndNothingElseIsTouched() async throws {
        let mine = StreamSubscription.quotes(["AAPL"], accounts: .only(["kept", "gone"]))
        var (stream, iterator, first, second, clock) = try await granted([mine, .quotes(["MSFT"]), .quotes(["TSLA"], accounts: .only(["kept"]))], accounts: ["kept", "gone"])

        first.push(accessChanged(removed: ["gone"]))
        _ = try await nextEvent(&iterator)
        // It comes back: the gateway does not widen what it narrowed, so neither does the replay.
        first.push(accessChanged(added: ["gone"]))
        _ = try await nextEvent(&iterator)

        let sent = try await replayed(&iterator, first, second, clock, accounts: ["kept", "gone"], count: 3)

        XCTAssertEqual(sent.map { $0["accounts"] as? [String] }, [["kept"], nil, ["kept"]])
        XCTAssertEqual(mine.accounts, .only(["kept", "gone"]))
        await stream.close()
    }

    func testAnAccountStillListedInAnotherModeIsKept() async throws {
        var (stream, iterator, first, second, clock) = try await granted([.quotes(["AAPL"], accounts: .only(["both"]))], accounts: [])

        first.push(accessChanged(added: ["both"]))
        _ = try await nextEvent(&iterator)
        first.push(accessChanged(removed: ["both"], mode: "paper"))
        _ = try await nextEvent(&iterator)

        let sent = try await replayed(&iterator, first, second, clock, accounts: ["both"], count: 1)

        XCTAssertEqual(sent.first?["accounts"] as? [String], ["both"])
        await stream.close()
    }

    func testTheLastAccountRemovedLeavesTheSourcesOrNothing() async throws {
        var (stream, iterator, first, second, clock) = try await granted(
            [.quotes(["AAPL"], accounts: .only(["gone"]), sources: ["massive"]), .quotes(["MSFT"], accounts: .only(["gone"]))], accounts: ["gone"])

        first.push(accessChanged(removed: ["gone"]))
        _ = try await nextEvent(&iterator)

        let sent = try await replayed(&iterator, first, second, clock, accounts: [], count: 1)

        XCTAssertEqual(sent.count, 1)
        XCTAssertEqual(sent.first?["symbols"] as? [String], ["AAPL"])
        XCTAssertEqual(sent.first?["sources"] as? [String], ["massive"])
        XCTAssertNil(sent.first?["accounts"])
        await stream.close()
    }

    func testAnAccountRemovedWhileDisconnectedIsSeenAtTheHello() async throws {
        var (stream, iterator, first, second, clock) = try await granted([.quotes(["AAPL"], accounts: .only(["kept", "gone", "never"]))], accounts: ["kept", "gone"])

        let sent = try await replayed(&iterator, first, second, clock, accounts: ["kept"], count: 1)

        // An id no `hello` listed is left for the server to refuse.
        XCTAssertEqual(sent.first?["accounts"] as? [String], ["kept", "never"])
        await stream.close()
    }

    func testWithNoAccountLeftAtTheHelloTheRefusalTellsTheCaller() async throws {
        var (stream, iterator, first, second, clock) = try await granted([.quotes(["AAPL"], accounts: .only(["gone"]))], accounts: ["gone"])

        let sent = try await replayed(&iterator, first, second, clock, accounts: [], count: 1)

        XCTAssertEqual(sent.first?["accounts"] as? [String], ["gone"])
        second.push(refusal("s1"))
        guard case .message(.error) = try await nextEvent(&iterator) else { return XCTFail("expected the refusal first") }

        do {
            _ = try await nextEvent(&iterator)
            XCTFail("expected the stream to end")
        } catch let error as TradersPostStreamError {
            XCTAssertEqual(error.kind, .subscriptionRefused)
        }

        await stream.close()
    }

    func testASubscribeUnderWayWhenAccessChangedIsSentAgainNarrowed() async throws {
        var (stream, iterator, first, _, _) = try await granted([.quotes(["AAPL"], accounts: .only(["kept", "gone"]))], accounts: ["kept", "gone"], answered: false)

        first.push(accessChanged(removed: ["gone"]))
        _ = try await nextEvent(&iterator)
        first.push(refusal("s1").replacingOccurrences(of: "validation_failed", with: "not_found"))
        await until("the narrowed subscribe") { first.sent.count >= 2 }
        XCTAssertEqual(try command(try XCTUnwrap(first.sent.last))["accounts"] as? [String], ["kept"])
        first.push(subscribed("s1", "sub_1"))

        guard case .message(.subscribed) = try await nextEvent(&iterator) else { return XCTFail("the refusal was reported") }

        XCTAssertEqual(first.sent.count, 2)
        await stream.close()
    }

    func testARefusedModifyIsNotSentAgainAfterAReconnect() async throws {
        let (stream, events, first, second, clock) = try await liveQuotes()
        var iterator = events

        try await stream.update(StreamSubscriptionHandle(number: 1), StreamSubscriptionChange(addSymbols: ["NOPE"], removeSymbols: ["AAPL"]))
        let modify = try command(try XCTUnwrap(first.sent.last))
        first.push(refusal(try XCTUnwrap(modify["id"] as? String)))
        _ = try await nextEvent(&iterator)

        try await reconnect(&iterator, first, second, clock)

        XCTAssertEqual(second.sent.count, 1)
        XCTAssertEqual(try command(try XCTUnwrap(second.sent.first))["symbols"] as? [String], ["AAPL"])

        await stream.close()
    }

    func testAQuotesSubscriptionWithNoSymbolAndNoSourceIsRefused() async throws {
        let connection = FakeConnection()
        let live = stream(FakeTransport([.connection(connection)]))

        do {
            _ = try await live.subscribe(.quotes([]))
            XCTFail("an empty quotes subscription was added")
        } catch let error as TradersPostStreamError {
            XCTAssertEqual(error.kind, .invalidCommand)
        }

        do {
            _ = try await live.subscribe(.quotes([], sources: ["massive"]))
            XCTFail("a quotes subscription with sources and no symbol was added")
        } catch let error as TradersPostStreamError {
            XCTAssertEqual(error.kind, .invalidCommand)
        }

        await live.close()

        let unused = FakeConnection()
        unused.push(hello())
        let transport = FakeTransport([.connection(unused)])
        var iterator = stream(transport, subscriptions: [.quotes([])]).makeAsyncIterator()

        do {
            _ = try await iterator.next()
            XCTFail("a stream of an empty quotes subscription started")
        } catch let error as TradersPostStreamError {
            XCTAssertEqual(error.kind, .invalidCommand)
        }

        XCTAssertEqual(transport.connects.count, 0)
    }

    func testRemovingTheLastSymbolOfASubscriptionWithSourcesHoldsItBack() async throws {
        let first = FakeConnection()
        let second = FakeConnection()
        let clock = ManualClock()
        let stream = stream(FakeTransport([.connection(first), .connection(second)]), clock: clock, subscriptions: [.quotes(["AAPL"], sources: ["massive"])])
        var iterator = stream.makeAsyncIterator()

        first.push(hello())
        _ = try await nextEvent(&iterator)
        await until("the subscribe") { first.sent.count >= 1 }
        first.push(subscribed("s1", "sub_1"))
        _ = try await nextEvent(&iterator)

        try await stream.update(StreamSubscriptionHandle(number: 1), StreamSubscriptionChange(removeSymbols: ["AAPL"]))
        try await reconnect(&iterator, first, second, clock)
        XCTAssertEqual(second.sent, [], "the gateway requires symbols for quotes, sources or not")

        await stream.close()
    }

    /// The gateway reads a list left out as "all" and refuses an empty one: a filter that matched nothing must not subscribe to everything.
    func testAnEmptyListTheCallerGaveIsSentAndOneLeftOutIsNot() async throws {
        let connection = FakeConnection()
        let subscriptions: [StreamSubscription] = [
            .quotes(["AAPL"], sources: []),
            .orders(assetClasses: [], events: []),
            .quotes(["AAPL"]),
            .ordersAndPositions(),
        ]
        let stream = stream(FakeTransport([.connection(connection)]), subscriptions: subscriptions)
        var iterator = stream.makeAsyncIterator()

        connection.push(hello())
        _ = try await nextEvent(&iterator)
        await until("the subscribes") { connection.sent.count >= 4 }
        let sent = try connection.sent.map { try command($0) }

        XCTAssertEqual(sent[0]["sources"] as? [String], [])
        XCTAssertEqual(sent[1]["asset_classes"] as? [String], [])
        XCTAssertEqual(sent[1]["events"] as? [String], [])

        for body in sent[2...] {
            XCTAssertNil(body["sources"])
            XCTAssertNil(body["asset_classes"])
            XCTAssertNil(body["events"])
        }

        await stream.close()
    }

    func testARefusedChangeOfAccountsIsTakenBack() async throws {
        let first = FakeConnection()
        let second = FakeConnection()
        let clock = ManualClock()
        let stream = stream(FakeTransport([.connection(first), .connection(second)]), clock: clock, endpoint: .trading, subscriptions: [.ordersAndPositions(accounts: .only(["a1"]))])
        var iterator = stream.makeAsyncIterator()

        first.push(hello())
        _ = try await nextEvent(&iterator)
        await until("the subscribe") { first.sent.count >= 1 }
        first.push(subscribed("s1", "sub_1"))
        _ = try await nextEvent(&iterator)

        try await stream.update(StreamSubscriptionHandle(number: 1), StreamSubscriptionChange(addAccounts: ["a2"], removeAccounts: ["a1"]))
        let modify = try command(try XCTUnwrap(first.sent.last))
        first.push(refusal(try XCTUnwrap(modify["id"] as? String)))
        _ = try await nextEvent(&iterator)

        try await reconnect(&iterator, first, second, clock)

        XCTAssertEqual(try command(try XCTUnwrap(second.sent.first))["accounts"] as? [String], ["a1"])

        await stream.close()
    }

    func testAnEmptiedQuotesSubscriptionIsNotSentUntilItHasASymbolAgain() async throws {
        let (stream, events, first, second, clock) = try await liveQuotes()
        var iterator = events

        try await stream.update(StreamSubscriptionHandle(number: 1), StreamSubscriptionChange(removeSymbols: ["AAPL"]))
        try await reconnect(&iterator, first, second, clock)
        XCTAssertEqual(second.sent, [], "a subscribe with no symbol is refused, and that ends the stream")

        try await stream.update(StreamSubscriptionHandle(number: 1), StreamSubscriptionChange(addSymbols: ["MSFT"]))
        await until("the subscribe") { second.sent.count >= 1 }
        let subscribe = try command(try XCTUnwrap(second.sent.first))
        XCTAssertEqual(subscribe["op"] as? String, "subscribe")
        XCTAssertEqual(subscribe["id"] as? String, "s1")
        XCTAssertEqual(subscribe["symbols"] as? [String], ["MSFT"])

        await stream.close()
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

    // MARK: what is left of a connection

    func testASubscribeAfterAFatalCloseIsRefusedWhileTheSocketIsStillClosing() async throws {
        let inner = FakeConnection()
        let connection = SlowClose(inner)
        let stream = stream(FakeTransport([.custom(connection)]))
        var iterator = stream.makeAsyncIterator()

        inner.push(hello())
        _ = try await nextEvent(&iterator)
        inner.closeFromServer(4403)

        await until("the close of the socket") { connection.closing }
        await assertSubscribeRefused(stream)
        connection.release()
    }

    func testASubscribeAfterTheOnlySubscriptionWasRefusedIsRefusedWhileTheSocketIsStillClosing() async throws {
        let inner = FakeConnection()
        let connection = SlowClose(inner)
        let stream = stream(FakeTransport([.custom(connection)]), subscriptions: [.quotes(["$$$"])])
        var iterator = stream.makeAsyncIterator()

        inner.push(hello())
        _ = try await nextEvent(&iterator)
        inner.push(refusal("s1"))
        _ = try await nextEvent(&iterator)

        await until("the close of the socket") { connection.closing }
        await assertSubscribeRefused(stream)
        connection.release()
    }

    func testAConnectionThatEndedLeavesNothingOnTheStopLatch() async throws {
        let connections = (0..<3).map { _ in FakeConnection() }
        let transport = FakeTransport(connections.map { .connection($0) })
        let sessions = Sessions()
        let clock = ManualClock()
        let runner = StreamRunner(endpoint: .market, subscriptions: [], options: options(), sessions: { try await sessions.open() }, transport: transport, clock: clock)
        let running = Task { await runner.run() }

        for index in 0..<2 {
            connections[index].closeFromServer(1006)
            let event = try await runner.queue.pop()
            guard case .reconnecting(let reconnect) = event else { return XCTFail("expected reconnecting, got \(String(describing: event))") }
            await until("the back-off sleep") { clock.isSleeping(for: reconnect.delay) && runner.stop.pendingCallbacks >= 1 }
            XCTAssertEqual(runner.stop.pendingCallbacks, 1, "the wait of the back-off and nothing of the connections before it")
            await clock.advance(by: reconnect.delay)
        }

        runner.stop.raise()
        runner.queue.finish()
        await running.value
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

    private func refusal(_ id: String, _ code: String = "validation_failed") -> String {
        #"{"type":"error","ts":"2026-01-02T15:04:07Z","id":"\#(id)","code":"\#(code)","message":"None of the symbols is valid."}"#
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
        // The clock moves only once the retry sleeps beside the heartbeat: a sleep parked after that would never come due.
        await until("the back-off of the renewal") { clock.sleeping >= 2 }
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
