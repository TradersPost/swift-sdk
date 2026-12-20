import XCTest
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import TradersPost

private let token = "contract-test-token"
private let strategy = UUID(uuidString: "5d0a3c7e-1b2f-4e8a-9c64-0f7a2b1d3e55")!

private func scenario(_ suffix: String) -> UUID {
    UUID(uuidString: "00000000-0000-0000-0000-" + suffix)!
}

private struct Recorded: Decodable {
    let method: String
    let path: String
    let headers: [String: String]
    let query: [String: String]
    let body: String
}

final class ContractTests: XCTestCase {
    private func baseURL() throws -> URL {
        guard let value = ProcessInfo.processInfo.environment["CONTRACT_BASE_URL"], !value.isEmpty, let url = URL(string: value) else {
            throw XCTSkip("CONTRACT_BASE_URL is not set: start `node contract/server.js 8089` and set it to http://127.0.0.1:8089")
        }
        return url
    }

    private func client(_ base: URL, token: String = token, maxRetries: Int = 2, session: URLSession? = nil) throws -> TradersPostClient {
        try TradersPostClient(token: token, baseURL: base, maxRetries: maxRetries, session: session)
    }

    private func mock(_ base: URL, _ path: String) async throws -> Data {
        let (data, _) = try await URLSession.shared.data(from: URL(string: base.absoluteString + path)!)
        return data
    }

    private func requests(_ base: URL) async throws -> [Recorded] {
        try JSONDecoder().decode([Recorded].self, from: try await mock(base, "/__requests"))
    }

    private func failure<T>(_ call: () async throws -> T) async -> TradersPostError {
        do {
            _ = try await call()
            XCTFail("expected a TradersPostError")
        } catch let error as TradersPostError {
            return error
        } catch {
            XCTFail("expected a TradersPostError, got \(error)")
        }
        return TradersPostError(kind: .configuration, message: "no error")
    }

    // MARK: reads

    func testAccountGetParsesTheAccount() async throws {
        let base = try baseURL()

        let account = try await client(base).account.get()

        XCTAssertEqual(account.id, "9a4c2e17-3d58-4b60-a1f9-7c0e5d8b3a26")
        XCTAssertEqual(account.name, "Wage Capital")
        XCTAssertTrue(account.isActive)
        XCTAssertEqual(account.timezone, "America/New_York")
    }

    func testEveryRequestCarriesTheTokenAndTheUserAgent() async throws {
        let base = try baseURL()
        _ = try await mock(base, "/__reset")

        _ = try await TradersPostClient(token: token, baseURL: base, userAgentSuffix: "my-app/2.0").account.get()

        let seen = try await requests(base)
        XCTAssertEqual(seen.first?.headers["authorization"], "Bearer " + token)
        XCTAssertTrue(seen.first?.headers["user-agent"]?.hasPrefix("traderspost-swift/") == true)
        XCTAssertTrue(seen.first?.headers["user-agent"]?.hasSuffix(" my-app/2.0") == true)
    }

    // MARK: pagination

    func testStrategiesListAllWalksEveryPageFollowingTheCursor() async throws {
        let base = try baseURL()
        _ = try await mock(base, "/__reset")

        var ids: [String] = []
        for try await strategy in try client(base).strategies.listAll(limit: 1) {
            ids.append(strategy.id)
        }

        XCTAssertEqual(ids, ["8f0c2b6e-4a1d-4f7e-9c35-2d1e7a9b0c11", "3b1f6c0a-7d24-4e8b-9a52-6c0d1e4f8a77"])

        let seen = try await requests(base)
        XCTAssertEqual(seen.count, 2)
        XCTAssertEqual(seen.first?.query["limit"], "1")
        XCTAssertNil(seen.first?.query["cursor"])
        XCTAssertEqual(seen.last?.query["cursor"], "page2")
    }

    func testListAllCollectsTheItemsAndAListAllThatStopsEarlyRequestsNoMore() async throws {
        let base = try baseURL()
        _ = try await mock(base, "/__reset")

        for try await _ in try client(base).strategies.listAll(limit: 1) {
            break
        }

        let count = try await requests(base).count
        XCTAssertEqual(count, 1)

        let all = try await client(base).strategies.listAll(limit: 1).collect()
        XCTAssertEqual(all.count, 2)
    }

    // MARK: writes and dry runs

    func testEnableAnswersTheWrittenResultAndSendsAnIdempotencyKey() async throws {
        let base = try baseURL()
        _ = try await mock(base, "/__reset")

        let enabled = try await client(base).strategies.enable(id: strategy)

        XCTAssertTrue(enabled.enabled)
        XCTAssertTrue(enabled.changed)

        let seen = try await requests(base)
        XCTAssertEqual(seen.count, 1)
        XCTAssertEqual(seen.first?.method, "POST")
        XCTAssertEqual(seen.first?.path, "/v1/strategies/" + "5d0a3c7e-1b2f-4e8a-9c64-0f7a2b1d3e55/enable")
        XCTAssertNil(seen.first?.query["dry_run"])
        XCTAssertNotNil(UUID(uuidString: seen.first?.headers["idempotency-key"] ?? ""))
    }

    func testIdsAreSentInLowerCaseInThePathAndTheQuery() async throws {
        let base = try baseURL()
        _ = try await mock(base, "/__reset")

        // `UUID.uuidString` is upper case, and so is an id a caller types.
        _ = try? await client(base).strategies.enable(id: "5D0A3C7E-1B2F-4E8A-9C64-0F7A2B1D3E55")
        _ = try? await client(base).strategies.list(webhookId: "5D0A3C7E-1B2F-4E8A-9C64-0F7A2B1D3E55")

        let seen = try await requests(base)
        XCTAssertEqual(seen.count, 2)
        XCTAssertEqual(seen.first?.path, "/v1/strategies/5d0a3c7e-1b2f-4e8a-9c64-0f7a2b1d3e55/enable")
        XCTAssertEqual(seen.last?.query["webhook_id"], "5d0a3c7e-1b2f-4e8a-9c64-0f7a2b1d3e55")
    }

    func testTheSameBodyIsTheSameBytesSoARetryUnderOneKeyIsTheSameRequest() async throws {
        let base = try baseURL()
        _ = try await mock(base, "/__reset")
        let order = CreateOrderInput(symbol: "AAPL", side: .buy, orderType: .limit).with(\.quantity, "10.5").with(\.limitPrice, "190.25")

        for _ in 0..<12 {
            _ = try? await client(base, maxRetries: 0).orders.create(id: strategy, body: order, idempotencyKey: "fixed-key")
        }

        let bodies = Set(try await requests(base).map(\.body))
        XCTAssertEqual(bodies.count, 1)
        let keys = try XCTUnwrap(bodies.first)
        XCTAssertTrue(keys.range(of: "\"limit_price\"")!.lowerBound < keys.range(of: "\"order_type\"")!.lowerBound, "the keys are sorted: \(keys)")
    }

    func testAnIdempotencyKeyOfTheCallerIsSentAsItIs() async throws {
        let base = try baseURL()
        _ = try await mock(base, "/__reset")

        _ = try await client(base).strategies.enable(id: strategy, idempotencyKey: "key-123")

        let sent = try await requests(base).first?.headers["idempotency-key"]
        XCTAssertEqual(sent, "key-123")
    }

    func testPreviewEnableAnswersThePreviewAndSendsDryRun() async throws {
        let base = try baseURL()
        _ = try await mock(base, "/__reset")

        let preview = try await client(base).strategies.previewEnable(id: strategy)

        XCTAssertEqual(preview.wouldChange.count, 1)
        XCTAssertEqual(preview.wouldChange.first?.id, "b80bb774-0288-4fda-81f2-01890375a60c")
        XCTAssertEqual(preview.wouldChange.first?.name, "Momentum")

        let seen = try await requests(base)
        XCTAssertEqual(seen.count, 1)
        XCTAssertEqual(seen.first?.method, "POST")
        XCTAssertEqual(seen.first?.path, "/v1/strategies/" + "5d0a3c7e-1b2f-4e8a-9c64-0f7a2b1d3e55/enable")
        XCTAssertEqual(seen.first?.query["dry_run"], "true")
    }

    func testAnOrderIsSentWithItsQuantityAsAStringAndAKey() async throws {
        let base = try baseURL()
        _ = try await mock(base, "/__reset")
        let order = CreateOrderInput(symbol: "AAPL", side: .buy, quantity: "10.5", orderType: .market)

        // What counts is what was sent, so the answer is not looked at.
        _ = try? await client(base).orders.create(id: strategy, body: order)

        let seen = try await requests(base)
        XCTAssertEqual(seen.count, 1)
        XCTAssertEqual(seen.first?.path, "/v1/connection-accounts/5d0a3c7e-1b2f-4e8a-9c64-0f7a2b1d3e55/orders")
        XCTAssertNotNil(seen.first?.headers["idempotency-key"])
        let body = try JSONSerialization.jsonObject(with: Data(try XCTUnwrap(seen.first?.body).utf8)) as? [String: Any]
        XCTAssertEqual(body?["quantity"] as? String, "10.5")
        XCTAssertEqual(body?["side"] as? String, "buy")
    }

    // MARK: errors

    func testAWrongTokenIsAnAuthenticationError() async throws {
        let base = try baseURL()

        let error = await failure { try await client(base, token: "wrong-token").account.get() }

        XCTAssertEqual(error.kind, .authentication)
        XCTAssertEqual(error.status, 401)
        XCTAssertEqual(error.code, "invalid_token")
        XCTAssertEqual(error.message, "The access token is not valid.")
        XCTAssertEqual(error.requestId, "7a37f7ba-9385-4701-98a5-f0f9de716dcf")
        XCTAssertEqual(error.problem?.status, 401)
        XCTAssertFalse(error.isRetryable)
    }

    func testEachStatusIsItsOwnKindAndANotFoundIsNotRetried() async throws {
        let base = try baseURL()
        _ = try await mock(base, "/__reset")
        let strategies = try client(base).strategies

        let expected: [(String, TradersPostError.Kind, Int, String)] = [
            ("000000000401", .authentication, 401, "unauthorized"),
            ("000000000402", .permission, 402, "payment_required"),
            ("000000000403", .permission, 403, "forbidden"),
            ("000000000404", .notFound, 404, "not_found"),
            ("000000000409", .conflict, 409, "conflict"),
            ("000000000422", .validation, 422, "unprocessable_content"),
            ("000000000500", .server, 500, "internal_server_error"),
        ]

        for (id, kind, status, code) in expected {
            let error = await failure { try await strategies.get(id: scenario(id)) }

            XCTAssertEqual(error.kind, kind, "status \(status)")
            XCTAssertEqual(error.status, status)
            XCTAssertEqual(error.code, code)
            XCTAssertEqual(error.requestId, "req-\(status)")
            XCTAssertTrue(error.message.hasPrefix("The mock answers \(status)"), error.message)
            XCTAssertFalse(error.message.contains("req-"), "the message must not carry headers or the body")
        }

        // One request each: none of these is retried.
        let count = try await requests(base).count
        XCTAssertEqual(count, expected.count)
    }

    func testAValidationErrorListsTheFieldsAndAnErrorCanBeCaughtByKind() async throws {
        let base = try baseURL()

        do {
            _ = try await client(base).strategies.get(id: scenario("000000000422"))
            XCTFail("expected a validation error")
        } catch let error as TradersPostError where error.kind == .validation {
            XCTAssertEqual(error.fieldErrors.map(\.field), ["quantity"])
            XCTAssertEqual(error.fieldErrors.first?.message, "Must be a decimal sent as a string.")
        }
    }

    func testARateLimitedCallIsRetriedThenReportsRetryAfter() async throws {
        let base = try baseURL()
        _ = try await mock(base, "/__reset")

        let error = await failure { try await client(base, maxRetries: 1).strategies.get(id: scenario("000000000429")) }

        XCTAssertEqual(error.kind, .rateLimited)
        XCTAssertEqual(error.status, 429)
        XCTAssertEqual(error.retryAfter, 1)
        XCTAssertTrue(error.isRetryable)
        XCTAssertEqual(error.headers["retry-after"], "1")
        let count = try await requests(base).count
        XCTAssertEqual(count, 2, "one attempt and one retry")
    }

    func testAFailingServerIsRetriedMaxRetriesTimes() async throws {
        let base = try baseURL()
        _ = try await mock(base, "/__reset")

        let error = await failure { try await client(base).strategies.get(id: scenario("000000000503")) }

        XCTAssertEqual(error.kind, .server)
        XCTAssertEqual(error.status, 503)
        let count = try await requests(base).count
        XCTAssertEqual(count, 3, "one attempt and two retries")
    }

    func testAReadIsRetriedAfterABare502AndAWriteIsNot() async throws {
        let base = try baseURL()
        _ = try await mock(base, "/__reset")

        _ = await failure { try await client(base).strategies.get(id: scenario("000000000502")) }
        let reads = try await requests(base).count
        XCTAssertEqual(reads, 3, "a read is retried after a 502")

        _ = try await mock(base, "/__reset")
        let error = await failure { try await client(base).strategies.enable(id: scenario("000000000502")) }
        let writes = try await requests(base).count

        XCTAssertEqual(error.status, 502)
        XCTAssertEqual(writes, 1, "a write is not retried after a bare 502")
    }

    func testAReadIsRetriedAfterATransient503() async throws {
        let base = try baseURL()
        _ = try await mock(base, "/__reset")

        _ = await failure { try await client(base).strategies.get(id: scenario("00000000f503")) }

        // The mock answers the normal answer of the route the second time, which a GET of one strategy does not have: 404.
        let count = try await requests(base).count
        XCTAssertEqual(count, 2)
    }

    func testAWriteIsRetriedWithTheSameKeyAfterA503ThatCarriesRetryAfter() async throws {
        let base = try baseURL()
        _ = try await mock(base, "/__reset")

        let error = await failure { try await client(base).strategies.enable(id: scenario("000000000503")) }

        XCTAssertEqual(error.status, 503)
        let keys = try await requests(base).compactMap { $0.headers["idempotency-key"] }
        XCTAssertEqual(keys.count, 3)
        XCTAssertEqual(Set(keys).count, 1)
    }

    func testAWriteIsNeverRetriedAfterA503WithoutRetryAfterAOutcomeUnknownA504OrAKeptKey() async throws {
        let cases: [(Int, [String: String], String)] = [
            (503, [:], "{}"),
            (504, ["Retry-After": "0"], "{}"),
            (503, ["Retry-After": "0"], #"{"status":503,"code":"service_unavailable","title":"x","type":"about:blank","outcome_unknown":true}"#),
            (503, ["Retry-After": "0", "Idempotency-Key-Kept": "true"], "{}"),
        ]

        for (status, headers, body) in cases {
            StubProtocol.reset(status: status, headers: headers, body: body)
            let configuration = URLSessionConfiguration.ephemeral
            configuration.protocolClasses = [StubProtocol.self]
            let client = try TradersPostClient(token: "any", session: URLSession(configuration: configuration))

            let error = await failure { try await client.strategies.enable(id: strategy) }

            XCTAssertEqual(error.status, status)
            XCTAssertEqual(StubProtocol.count, 1, "a write answered \(status) \(headers) is not retried")

            StubProtocol.count = 0
            _ = await failure { try await client.strategies.get(id: strategy) }
            XCTAssertEqual(StubProtocol.count, 3, "a read answered \(status) is retried")
        }
    }

    func testAWriteIsNotRetriedAfterATimeoutButItIsAfterARefusedConnection() async throws {
        let refused = try TradersPostClient(token: token, baseURL: URL(string: "http://127.0.0.1:9")!, timeout: 5, maxRetries: 2)

        let error = await failure { try await refused.strategies.enable(id: strategy) }
        XCTAssertEqual(error.kind, .connection)
        XCTAssertTrue(error.isSafeToRetryWrite)

        let timedOut = TradersPostError(kind: .connection, message: "t", underlying: URLError(.timedOut))
        XCTAssertTrue(timedOut.isRetryable)
        XCTAssertFalse(timedOut.isSafeToRetryWrite)
        XCTAssertFalse(TradersPostError(kind: .connection, message: "t", underlying: URLError(.networkConnectionLost)).isSafeToRetryWrite)
    }

    func testNoRetriesWhenMaxRetriesIsZero() async throws {
        let base = try baseURL()
        _ = try await mock(base, "/__reset")

        _ = await failure { try await client(base, maxRetries: 0).strategies.get(id: scenario("000000000502")) }

        let count = try await requests(base).count
        XCTAssertEqual(count, 1)
    }

    // MARK: retries

    func testAWriteThatMetA503IsRetriedWithTheSameIdempotencyKey() async throws {
        let base = try baseURL()
        _ = try await mock(base, "/__reset")

        let enabled = try await client(base).strategies.enable(id: scenario("00000000f503"))

        XCTAssertTrue(enabled.enabled)

        let seen = try await requests(base)
        XCTAssertEqual(seen.count, 2)
        let keys = seen.compactMap { $0.headers["idempotency-key"] }
        XCTAssertEqual(keys.count, 2)
        XCTAssertEqual(keys.first, keys.last)
    }

    func testARateLimitedWriteIsRetriedAfterTheTimeRetryAfterSays() async throws {
        let base = try baseURL()
        _ = try await mock(base, "/__reset")
        let started = Date()

        _ = try await client(base).strategies.enable(id: scenario("00000000f429"))

        XCTAssertGreaterThanOrEqual(Date().timeIntervalSince(started), 0.9)

        let keys = try await requests(base).compactMap { $0.headers["idempotency-key"] }
        XCTAssertEqual(keys.count, 2)
        XCTAssertEqual(keys.first, keys.last)
    }

    // MARK: configuration

    func testAClientWithoutATokenCannotBeMade() throws {
        unsetenv("TRADERSPOST_TOKEN")

        XCTAssertThrowsError(try TradersPostClient()) { error in
            XCTAssertEqual((error as? TradersPostError)?.kind, .configuration)
            XCTAssertTrue((error as? TradersPostError)?.message.contains("TRADERSPOST_TOKEN") == true)
        }
        XCTAssertThrowsError(try TradersPostClient(token: "  "))
        XCTAssertThrowsError(try TradersPostClient(token: "x", maxRetries: -1))
        XCTAssertThrowsError(try TradersPostClient(token: "x", timeout: 0))
    }

    func testTheTokenIsReadFromTheEnvironmentWhenNoneIsPassed() async throws {
        let base = try baseURL()
        setenv("TRADERSPOST_TOKEN", token, 1)
        defer { unsetenv("TRADERSPOST_TOKEN") }

        let account = try await TradersPostClient(baseURL: base).account.get()

        XCTAssertEqual(account.name, "Wage Capital")
    }

    func testAnUnreachableServerIsAConnectionError() async throws {
        let client = try TradersPostClient(token: token, baseURL: URL(string: "http://127.0.0.1:9")!, timeout: 5, maxRetries: 0)

        let error = await failure { try await client.account.get() }

        XCTAssertEqual(error.kind, .connection)
        XCTAssertNil(error.status)
        XCTAssertNotNil(error.underlying)
    }

    // MARK: testing your code

    func testASessionThatIsPassedInIsTheOneTheClientSendsWith() async throws {
        StubProtocol.reset(status: 200, headers: [:], body: StubProtocol.account)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StubProtocol.self]
        let client = try TradersPostClient(token: "any", session: URLSession(configuration: configuration))

        let account = try await client.account.get()

        XCTAssertEqual(account.name, "Stubbed Capital")
        XCTAssertEqual(StubProtocol.count, 1)
    }

    private func stubbed(status: Int = 200, headers: [String: String] = [:], body: String, maxRetries: Int = 0, baseURL: URL? = nil) throws -> TradersPostClient {
        StubProtocol.reset(status: status, headers: headers, body: body)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StubProtocol.self]

        return try TradersPostClient(token: "any", baseURL: baseURL, maxRetries: maxRetries, session: URLSession(configuration: configuration))
    }

    func testAValueTheSDKDoesNotKnowIsKeptAndANullIsNotAFailure() async throws {
        let client = try stubbed(body: #"{"id":"1","name":"N","status":"a_new_status","timezone":"UTC","is_active":true}"#)
        let account = try await client.account.get()

        XCTAssertEqual(account.status, .unrecognized("a_new_status"))
        XCTAssertEqual(account.status.rawValue, "a_new_status")

        let nulled = try await stubbed(body: #"{"id":"1","name":"N","status":null,"timezone":"UTC","is_active":true}"#).account.get()

        XCTAssertEqual(nulled.status, .unrecognized(""))
        XCTAssertEqual(AccountStatus.paid.rawValue, "paid")
        XCTAssertEqual(AccountStatus(rawValue: "paid"), .paid)
    }

    func testADecodingFailureNamesWhereInTheAnswerItHappened() async throws {
        let client = try stubbed(body: #"{"id":"1","name":"N","status":"paid","timezone":"UTC","is_active":"yes"}"#)

        let error = await failure { try await client.account.get() }

        XCTAssertEqual(error.kind, .decoding)
        XCTAssertTrue(error.message.contains("is_active"), error.message)
        XCTAssertTrue(error.underlying is DecodingError, "the cause is the DecodingError, not a type of the plumbing")
    }

    func testAnErrorAnswerThatIsNotAProblemShowsItsStatusAndTheStartOfItsBody() async throws {
        let client = try stubbed(status: 502, body: "<html>\n<h1>Bad   Gateway</h1>\n</html>")

        let error = await failure { try await client.account.get() }

        XCTAssertEqual(error.kind, .server)
        XCTAssertEqual(error.message, "HTTP 502: <html> <h1>Bad Gateway</h1> </html>")
        XCTAssertNil(error.underlying)
    }

    func testTheBaseURLIsReadFromTheEnvironmentWhenNonePassed() async throws {
        setenv("TRADERSPOST_BASE_URL", "http://staging.invalid:8123", 1)
        defer { unsetenv("TRADERSPOST_BASE_URL") }

        _ = try await stubbed(body: StubProtocol.account).account.get()

        XCTAssertEqual(StubProtocol.lastURL?.host, "staging.invalid")
        XCTAssertEqual(StubProtocol.lastURL?.port, 8123)

        setenv("TRADERSPOST_BASE_URL", "not a url", 1)
        XCTAssertThrowsError(try TradersPostClient(token: "any"))
    }

    func testAnObserverSeesTheStatusAndTheHeadersOfEveryAnswer() async throws {
        let seen = LockedBox<[ResponseInfo]>([])
        StubProtocol.reset(status: 200, headers: ["X-Request-Id": "req_1", "Idempotent-Replayed": "true"], body: StubProtocol.account)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StubProtocol.self]
        let client = try TradersPostClient(token: "any", session: URLSession(configuration: configuration), responseObserver: { info in seen.append(info) })

        _ = try await client.account.get()

        XCTAssertEqual(seen.value.count, 1)
        XCTAssertEqual(seen.value.first?.requestId, "req_1")
        XCTAssertEqual(seen.value.first?.idempotentReplayed, true)
        XCTAssertEqual(seen.value.first?.status, 200)
    }

    func testWhatReachesABrokerIsRetriedOnlyAfterA429ButOtherWritesAfterA503WithRetryAfter() async throws {
        let order = CreateOrderInput(symbol: "AAPL", side: .buy, orderType: .market).with(\.quantity, "1")
        let unavailable = ["Retry-After": "0"]

        let broker = try stubbed(status: 503, headers: unavailable, body: #"{"title":"x","status":503}"#, maxRetries: 2)
        _ = await failure { try await broker.orders.create(id: strategy, body: order) }
        XCTAssertEqual(StubProtocol.count, 1, "an order is not sent again after a 503, Retry-After or not")

        _ = await failure { try await broker.orders.previewCreate(id: strategy, body: order) }
        XCTAssertEqual(StubProtocol.count, 2, "nor is its preview")

        let ordinary = try stubbed(status: 503, headers: unavailable, body: #"{"title":"x","status":503}"#, maxRetries: 2)
        _ = await failure { try await ordinary.strategies.enable(id: strategy) }
        XCTAssertEqual(StubProtocol.count, 3, "another write is sent again after a 503 with Retry-After")

        let limited = try stubbed(status: 429, headers: unavailable, body: #"{"title":"x","status":429}"#, maxRetries: 2)
        _ = await failure { try await limited.orders.create(id: strategy, body: order) }
        XCTAssertEqual(StubProtocol.count, 3, "an order is sent again after a 429")

        let close = try stubbed(status: 502, body: #"{"title":"x","status":502}"#, maxRetries: 2)
        _ = await failure { try await close.positions.closeAll(id: strategy) }
        XCTAssertEqual(StubProtocol.count, 1, "closing positions is not sent again after a 502")
    }

    func testACallCanAnswerItsValueWithWhatTheAPIAnswered() async throws {
        StubProtocol.reset(status: 200, headers: ["X-Request-Id": "req_9", "Idempotent-Replayed": "true"], body: StubProtocol.account)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StubProtocol.self]
        let client = try TradersPostClient(token: "any", session: URLSession(configuration: configuration))

        let (account, response) = try await client.withResponse { try await client.account.get() }

        XCTAssertEqual(account.name, "Stubbed Capital")
        XCTAssertEqual(response.requestId, "req_9")
        XCTAssertTrue(response.idempotentReplayed)
        XCTAssertEqual(response.status, 200)
    }

    func testListAllOfADoubleCanBeBuiltWithoutANetwork() async throws {
        let items = try await PagedItems(items: [1, 2, 3]).collect()

        XCTAssertEqual(items, [1, 2, 3])
    }

    func testAResourceCanBeReplacedByATestDouble() async throws {
        let json = #"{"id":"1","name":"Fake","status":"paid","timezone":"UTC","is_active":true}"#
        let account = try JSONDecoder().decode(AccountDetails.self, from: Data(json.utf8))

        let name = try await accountName(from: FakeAccount(account: account))

        XCTAssertEqual(name, "Fake")
    }
}

/// Code of an app: it takes the one resource it uses, as a protocol.
private func accountName(from resource: any AccountResourceProtocol) async throws -> String {
    try await resource.get().name
}

private struct FakeAccount: AccountResourceProtocol {
    let account: AccountDetails

    func get() async throws -> AccountDetails { account }
}

/// Answers every request itself, so no network is needed.
private final class StubProtocol: URLProtocol, @unchecked Sendable {
    static let account = #"{"id":"1","name":"Stubbed Capital","status":"paid","timezone":"UTC","is_active":true}"#
    nonisolated(unsafe) static var count = 0
    nonisolated(unsafe) static var lastURL: URL?
    nonisolated(unsafe) static var status = 200
    nonisolated(unsafe) static var headers: [String: String] = [:]
    nonisolated(unsafe) static var body = account

    static func reset(status: Int, headers: [String: String], body: String) {
        count = 0
        self.status = status
        self.headers = headers
        self.body = body
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        StubProtocol.count += 1
        StubProtocol.lastURL = request.url
        let body = StubProtocol.body
        let response = HTTPURLResponse(url: request.url!, statusCode: StubProtocol.status, httpVersion: "HTTP/1.1", headerFields: StubProtocol.headers.merging(["Content-Type": "application/json"]) { $1 })!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

private final class LockedBox<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Value

    init(_ value: Value) { stored = value }

    var value: Value { lock.lock(); defer { lock.unlock() }; return stored }

    func append<E>(_ element: E) where Value == [E] { lock.lock(); stored.append(element); lock.unlock() }
}
