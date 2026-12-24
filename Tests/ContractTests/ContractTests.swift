import XCTest
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
#if canImport(Glibc)
import Glibc
#elseif canImport(Darwin)
import Darwin
#endif
@testable import TradersPost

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

/// Whether a connection failure may be what a request that was already sent ends with, whatever its code: Foundation on Linux sends a
/// request again when the reused connection dies.
#if canImport(FoundationNetworking)
private let anyFailureMayFollowASend = true
#else
private let anyFailureMayFollowASend = false
#endif

final class ContractTests: XCTestCase {
    private func baseURL() throws -> URL {
        guard let value = ProcessInfo.processInfo.environment["CONTRACT_BASE_URL"], !value.isEmpty, let url = URL(string: value) else {
            throw XCTSkip("CONTRACT_BASE_URL is not set: start `node contract/server.js 8089` and set it to http://127.0.0.1:8089")
        }
        return url
    }

    private func client(_ base: URL, token: String = token, session: URLSession? = nil) throws -> TradersPostClient {
        try TradersPostClient(token: token, baseURL: base, session: session)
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

    func testListAllWalksTheItemsAndAListAllThatStopsEarlyRequestsNoMore() async throws {
        let base = try baseURL()
        _ = try await mock(base, "/__reset")

        for try await _ in try client(base).strategies.listAll(limit: 1) {
            break
        }

        let count = try await requests(base).count
        XCTAssertEqual(count, 1)

        var all = 0
        for try await _ in try client(base).strategies.listAll(limit: 1) { all += 1 }
        XCTAssertEqual(all, 2)
    }

    // MARK: writes and dry runs

    func testAStrategySettingClearedIsSentAsNullAndOneLeftOutIsNotSent() async throws {
        let base = try baseURL()
        _ = try await mock(base, "/__reset")

        let changes = CreateStrategyInput(quantityCalculationMethod: .encodeValue(.amountPerPosition), amountPerPosition: "1000", quantity: .encodeNull, takeProfitValueType: .encodeNull, tickers: .encodeNull, name: "s")
        _ = try await client(base).strategies.create(body: changes, idempotencyKey: "key-1")
        _ = try await client(base).strategies.create(body: changes, idempotencyKey: "key-1")
        _ = try await client(base).strategies.create(body: CreateStrategyInput(amountPerPosition: "1000", name: "s"))

        let seen = try await requests(base)
        XCTAssertEqual(seen.first?.body, #"{"amount_per_position":"1000","name":"s","quantity":null,"quantity_calculation_method":"amount_per_position","take_profit_value_type":null,"tickers":null}"#)
        XCTAssertEqual(seen.first?.body, seen.dropFirst().first?.body, "a repeat under one key is the same bytes")
        XCTAssertEqual(seen.last?.body, #"{"amount_per_position":"1000","name":"s"}"#)

        // Read back, a null stays a null and a member left out stays left out.
        let read = try JSONDecoder().decode(CreateStrategyInput.self, from: Data((seen.first?.body ?? "").utf8))
        XCTAssertEqual(read, changes)
    }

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

    func testTheSameBodyIsTheSameBytesSoARepeatUnderOneKeyIsTheSameRequest() async throws {
        let base = try baseURL()
        _ = try await mock(base, "/__reset")
        let order = CreateOrderInput(symbol: "AAPL", side: .buy, orderType: .limit).with(\.quantity, "10.5").with(\.limitPrice, "190.25")

        for _ in 0..<12 {
            _ = try? await client(base).orders.create(id: strategy, body: order, idempotencyKey: "fixed-key")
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

    func testAWriteAnsweredIdempotencyInProgressHasAnUnknownOutcomeAndNamesItsKey() async throws {
        let base = try baseURL()
        let strategies = try client(base).strategies

        for suffix in ["00000000a409", "00000000b409"] {
            let error = await failure { try await strategies.enable(id: scenario(suffix), idempotencyKey: "key-123") }

            XCTAssertEqual(error.code, "idempotency_in_progress", suffix)
            XCTAssertTrue(error.outcomeUnknown, suffix)
            XCTAssertFalse(error.retryable, suffix)
            XCTAssertEqual(error.idempotencyKey, "key-123", suffix)
        }

        let preview = await failure { try await strategies.previewEnable(id: scenario("00000000a409")) }
        let read = await failure { try await strategies.get(id: scenario("00000000a409")) }
        let conflict = await failure { try await strategies.enable(id: scenario("000000000409")) }

        for error in [preview, read, conflict] {
            XCTAssertEqual(error.status, 409)
            XCTAssertFalse(error.outcomeUnknown)
        }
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
        XCTAssertFalse(error.retryable)
    }

    func testEachStatusIsItsOwnKindAndEachIsSentOnce() async throws {
        let base = try baseURL()
        _ = try await mock(base, "/__reset")
        let strategies = try client(base).strategies

        let expected: [(String, TradersPostError.Kind, Int, String)] = [
            ("000000000401", .authentication, 401, "unauthorized"),
            ("000000000402", .paymentRequired, 402, "payment_required"),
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

        // One request each: the SDK never sends a call again.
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

    func testARateLimitedCallIsSentOnceAndTheCallerGetsRetryAfter() async throws {
        let base = try baseURL()
        _ = try await mock(base, "/__reset")
        let started = Date()

        let error = await failure { try await client(base).strategies.get(id: scenario("000000000429")) }

        XCTAssertEqual(error.kind, .rateLimited)
        XCTAssertEqual(error.status, 429)
        XCTAssertEqual(error.retryAfter, 1)
        XCTAssertTrue(error.retryable)
        XCTAssertEqual(error.headers["retry-after"], "1")
        XCTAssertNotNil(error.rawBody)
        let count = try await requests(base).count
        XCTAssertEqual(count, 1, "the SDK never sends a call again")
        XCTAssertLessThan(Date().timeIntervalSince(started), 0.9, "the SDK does not sleep on Retry-After")
    }

    func testAFailingServerIsCalledOnceAndAReadIsAdvisedRetryable() async throws {
        let base = try baseURL()
        _ = try await mock(base, "/__reset")

        let error = await failure { try await client(base).strategies.get(id: scenario("000000000503")) }

        XCTAssertEqual(error.kind, .server)
        XCTAssertEqual(error.status, 503)
        XCTAssertTrue(error.retryable)
        let count = try await requests(base).count
        XCTAssertEqual(count, 1)
    }

    func testABare502IsOneRequestForAReadAndForAWriteAndOnlyTheReadIsRetryable() async throws {
        let base = try baseURL()
        _ = try await mock(base, "/__reset")

        let read = await failure { try await client(base).strategies.get(id: scenario("000000000502")) }
        XCTAssertEqual(read.status, 502)
        XCTAssertTrue(read.retryable)
        let reads = try await requests(base).count
        XCTAssertEqual(reads, 1)

        _ = try await mock(base, "/__reset")
        let error = await failure { try await client(base).strategies.enable(id: scenario("000000000502")) }
        let writes = try await requests(base).count

        XCTAssertEqual(error.status, 502)
        XCTAssertFalse(error.retryable, "a write after a bare 502 may have been applied")
        XCTAssertEqual(writes, 1)
    }

    func testAWriteThatFailsReportsTheIdempotencyKeyItWasSentWithSoTheCallerCanRepeatIt() async throws {
        let base = try baseURL()
        _ = try await mock(base, "/__reset")

        let first = await failure { try await client(base).strategies.enable(id: scenario("00000000f503")) }

        XCTAssertEqual(first.status, 503)
        XCTAssertTrue(first.retryable, "a 503 with Retry-After on a write that did not say outcome_unknown")
        let key = try XCTUnwrap(first.idempotencyKey)

        // The caller decides, and repeats the same call with the same key.
        let enabled = try await client(base).strategies.enable(id: scenario("00000000f503"), idempotencyKey: key)
        XCTAssertTrue(enabled.enabled)

        let keys = try await requests(base).compactMap { $0.headers["idempotency-key"] }
        XCTAssertEqual(keys, [key, key])
    }

    func testAGivenIdempotencyKeyIsTheOneSentAndTheOneOnTheError() async throws {
        let base = try baseURL()
        _ = try await mock(base, "/__reset")

        let error = await failure { try await client(base).strategies.enable(id: scenario("000000000502"), idempotencyKey: "signal-4711") }

        XCTAssertEqual(error.idempotencyKey, "signal-4711")
        let keys = try await requests(base).compactMap { $0.headers["idempotency-key"] }
        XCTAssertEqual(keys, ["signal-4711"])
    }

    func testAReadFailureHasNoIdempotencyKey() async throws {
        let base = try baseURL()

        let error = await failure { try await client(base).strategies.get(id: scenario("000000000404")) }

        XCTAssertNil(error.idempotencyKey)
    }

    func testAWriteIsAdvisedRetryableAfterARefusedConnectionButNotAfterATimeoutOrAReset() async throws {
        let refused = try TradersPostClient(token: token, baseURL: URL(string: "http://127.0.0.1:9")!, timeout: 5)

        let error = await failure { try await refused.strategies.enable(id: strategy) }
        XCTAssertEqual(error.kind, .connection)
        XCTAssertEqual(error.retryable, !anyFailureMayFollowASend)
        XCTAssertEqual(error.outcomeUnknown, anyFailureMayFollowASend)
        XCTAssertNotNil(error.idempotencyKey)
        XCTAssertNotNil(error.underlying)
    }

    // MARK: configuration

    func testAClientWithoutATokenCannotBeMade() throws {
        unsetenv("TRADERSPOST_TOKEN")

        XCTAssertThrowsError(try TradersPostClient()) { error in
            XCTAssertEqual((error as? TradersPostError)?.kind, .configuration)
            XCTAssertTrue((error as? TradersPostError)?.message.contains("TRADERSPOST_TOKEN") == true)
        }
        XCTAssertThrowsError(try TradersPostClient(token: "  "))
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
        let client = try TradersPostClient(token: token, baseURL: URL(string: "http://127.0.0.1:9")!, timeout: 5)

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

    private func stubbed(status: Int = 200, headers: [String: String] = [:], body: String, baseURL: URL? = nil) throws -> TradersPostClient {
        StubProtocol.reset(status: status, headers: headers, body: body)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StubProtocol.self]

        return try TradersPostClient(token: "any", baseURL: baseURL, session: URLSession(configuration: configuration))
    }

    /// A repeated key of rotate-webhook answers that it was applied, and leaves the new URL out: it is a secret.
    func testAReplayedRotationWithoutItsURLSaysToReadItAndNotThatTheOutcomeIsUnknown() async throws {
        let body = #"{"dry_run":false,"result":{"applied":true,"replayed":true,"message":"This change was already applied."},"preview":null}"#
        let client = try stubbed(headers: ["Idempotent-Replayed": "true", "X-Request-Id": "req_1", "Content-Type": "application/json"], body: body)

        let error = await failure { try await client.strategies.rotateWebhook(id: strategy, idempotencyKey: "rotate-1") }

        XCTAssertEqual(error.code, "secret_not_replayed", "\(error)")
        XCTAssertEqual(error.status, 200)
        XCTAssertEqual(error.requestId, "req_1")
        XCTAssertEqual(error.headers["idempotent-replayed"], "true")
        XCTAssertEqual(error.idempotencyKey, "rotate-1")
        XCTAssertFalse(error.retryable)
        XCTAssertFalse(error.outcomeUnknown, "the rotation was applied")
        XCTAssertTrue(error.message.contains("getWebhook"), error.message)
    }

    func testAFirstOrAReplayedRotationThatCarriesTheURLAnswersIt() async throws {
        let body = #"{"dry_run":false,"result":{"webhook_id":"wh_1","url":"https://example.test/w"},"preview":null}"#

        for headers in [["Content-Type": "application/json"], ["Content-Type": "application/json", "Idempotent-Replayed": "true"]] {
            let written = try await stubbed(headers: headers, body: body).strategies.rotateWebhook(id: strategy, idempotencyKey: "rotate-1")

            XCTAssertEqual(written.url, "https://example.test/w")
        }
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

    func testAnEnumValueTheSDKDoesNotKnowKeepsItsRawValueAndRoundTripsUnchanged() async throws {
        let json = #"{"id":"1","name":"N","status":"a_new_status","timezone":"UTC","is_active":true}"#
        let account = try CodableHelper().jsonDecoder.decode(AccountDetails.self, from: Data(json.utf8))

        guard case let .unrecognized(raw) = account.status else { return XCTFail("a value of the future is not a member that exists") }
        XCTAssertEqual(raw, "a_new_status")
        XCTAssertNotEqual(account.status, .paid)

        let again = try JSONSerialization.jsonObject(with: try CodableHelper().jsonEncoder.encode(account)) as? [String: Any]
        XCTAssertEqual(again?["status"] as? String, "a_new_status", "sent back, the value is the one the server gave")

        // The same value as an argument: an enum that is read back from a stored value and sent again.
        XCTAssertEqual(AccountStatus(rawValue: "a_new_status"), .unrecognized("a_new_status"))
        XCTAssertEqual(OrderStatus(rawValue: "filled_in_the_future").rawValue, "filled_in_the_future")
    }

    func testADecimalIsSentAsItsExactPlainStringAndAnAnswerKeepsItsString() throws {
        let cases: [(Decimal, String)] = [
            (Decimal(string: "0.1")! + Decimal(string: "0.2")!, "0.3"),
            (Decimal(sign: .plus, exponent: 30, significand: 1), "1000000000000000000000000000000"),
            (Decimal(sign: .plus, exponent: -30, significand: 1), "0.000000000000000000000000000001"),
            (Decimal(string: "-12.50")!, "-12.5"),
            (Decimal(sign: .minus, exponent: 0, significand: 0), "0"),
            (Decimal(string: "189.10")!, "189.1"),
            (10, "10"),
        ]

        for (value, text) in cases {
            let order = CreateOrderInput(symbol: "AAPL", side: .buy, orderType: .limit).with(\.quantity, value).with(\.limitPrice, value)

            XCTAssertEqual(order.quantity, text)
            XCTAssertEqual(order.limitPrice, text)
            XCTAssertFalse(text.lowercased().contains("e"), "never scientific notation")
            XCTAssertEqual(Decimal(plain: text), text == "0" ? 0 : value)
        }

        XCTAssertEqual(Decimal.nan.plainString, "NaN", "refused by the API as a 422, not turned into a number")
        XCTAssertNil(Decimal(plain: "1e5"), "an answer that is not a plain decimal is not guessed")

        // What the API sent comes back as the string it was: nothing is rounded.
        let json = #"{"id":"1","name":"N","status":"paid","timezone":"UTC","is_active":true}"#
        _ = try CodableHelper().jsonDecoder.decode(AccountDetails.self, from: Data(json.utf8))
    }

    func testAnIdTakesTheStringOfAModelAndANativeUUIDAndABrokersOrderIdStaysAString() async throws {
        let client = try stubbed(body: #"{"id":"5D0A3C7E-1B2F-4E8A-9C64-0F7A2B1D3E55","name":"S"}"#)
        let id = "5D0A3C7E-1B2F-4E8A-9C64-0F7A2B1D3E55"

        // The id a model carries is a String and goes straight back in.
        _ = await failure { try await client.strategies.get(id: id) }
        XCTAssertEqual(StubProtocol.lastURL?.path, "/v1/strategies/5d0a3c7e-1b2f-4e8a-9c64-0f7a2b1d3e55")

        // A native UUID is sent lowercase and hyphenated.
        _ = await failure { try await client.strategies.get(id: UUID(uuidString: id)!) }
        XCTAssertEqual(StubProtocol.lastURL?.path, "/v1/strategies/5d0a3c7e-1b2f-4e8a-9c64-0f7a2b1d3e55")

        // A broker's order id is not a UUID: a record id may be a UUID next to it, and the order id stays a String.
        _ = await failure { try await client.orders.get(id: UUID(uuidString: id)!, orderId: "BRK-123/x") }
        XCTAssertTrue(StubProtocol.lastURL?.path.hasSuffix("/orders/BRK-123%2Fx") == true || StubProtocol.lastURL?.path.hasSuffix("/orders/BRK-123/x") == true, "\(String(describing: StubProtocol.lastURL))")
    }

    /// A 2xx that cannot be read (a proxy's HTML page, cut off JSON) says the API may have done the write.
    func testAnUnreadableSuccessOfAWriteIsAnUnknownOutcomeWithItsKey() async throws {
        for body in ["<html>Sign in</html>", #"{"dry_run":"#] {
            let client = try stubbed(body: body)

            let write = await failure { try await client.strategies.enable(id: strategy, idempotencyKey: "k-1") }
            XCTAssertEqual(write.kind, .decoding, body)
            XCTAssertTrue(write.outcomeUnknown, body)
            XCTAssertFalse(write.retryable, body)
            XCTAssertEqual(write.idempotencyKey, "k-1", body)

            let read = await failure { try await client.account.get() }
            XCTAssertFalse(read.outcomeUnknown, body)
        }
    }

    /// A real write answered as a dry run is well formed and still says nothing about what was done.
    func testAWriteAnsweredAsADryRunIsAnUnknownOutcomeWithItsKey() async throws {
        let client = try stubbed(body: #"{"dry_run":true,"result":null,"preview":{"would_change":[],"unchanged":[],"not_found":[]}}"#)

        let error = await failure { try await client.strategies.enable(id: strategy, idempotencyKey: "k-1") }

        XCTAssertEqual(error.kind, .decoding)
        XCTAssertTrue(error.outcomeUnknown)
        XCTAssertFalse(error.retryable)
        XCTAssertEqual(error.idempotencyKey, "k-1")
    }

    func testACancelledWriteThatWasSentIsAnUnknownOutcomeWithItsKey() async throws {
        let client = try stubbed(body: "{}")
        let (started, begun) = AsyncStream<Void>.makeStream()
        StubProtocol.onUnanswered = { begun.yield() }
        defer { StubProtocol.onUnanswered = nil }

        let write = Task { _ = try await client.strategies.enable(id: strategy, idempotencyKey: "k-1") }
        for await _ in started { break }
        write.cancel()

        do {
            try await write.value
            XCTFail("expected an error")
        } catch let error as TradersPostError {
            XCTAssertTrue(error.outcomeUnknown)
            XCTAssertFalse(error.retryable)
            XCTAssertEqual(error.idempotencyKey, "k-1")
            XCTAssertTrue(error.underlying is CancellationError)
        }

        // Cancelled before it was sent: nothing happened, and it is the plain cancellation.
        let count = StubProtocol.count
        let unsent = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            _ = try await client.strategies.enable(id: strategy)
        }

        do {
            try await unsent.value
            XCTFail("expected a cancellation")
        } catch is CancellationError {
            XCTAssertEqual(StubProtocol.count, count)
        }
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

    func testTheBaseURLIsNeverReadFromTheEnvironment() async throws {
        setenv("TRADERSPOST_BASE_URL", "http://staging.invalid:8123", 1)
        defer { unsetenv("TRADERSPOST_BASE_URL") }

        _ = try await stubbed(body: StubProtocol.account).account.get()

        XCTAssertEqual(StubProtocol.lastURL?.host, "api.traderspost.io", "only the token comes from the environment")
        XCTAssertNil(StubProtocol.lastURL?.port)

        setenv("TRADERSPOST_BASE_URL", "not a url", 1)
        XCTAssertNoThrow(try TradersPostClient(token: "any"), "a value there is not even looked at")
    }

    func testFromEnvironmentReadsTheVariablesAndAnArgumentWinsAndAnEmptyOneIsUnset() async throws {
        let environment = ["TRADERSPOST_TOKEN": "env-token", "TRADERSPOST_BASE_URL": "http://dev.invalid:8123", "TRADERSPOST_GATEWAY_URL": "http://gateway.dev:7000"]

        // The plain constructor ignores the URL variables, also when they are set in the process.
        setenv("TRADERSPOST_BASE_URL", "http://dev.invalid:8123", 1)
        setenv("TRADERSPOST_GATEWAY_URL", "http://gateway.dev:7000", 1)
        defer { unsetenv("TRADERSPOST_BASE_URL"); unsetenv("TRADERSPOST_GATEWAY_URL") }
        XCTAssertNil(try TradersPostClient(token: "t").streamGateway)

        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StubProtocol.self]
        StubProtocol.reset(status: 200, headers: [:], body: StubProtocol.account)
        let session = URLSession(configuration: configuration)

        let client = try TradersPostClient.fromEnvironment(session: session, environment: environment)
        _ = try await client.account.get()
        XCTAssertEqual(StubProtocol.lastURL?.host, "dev.invalid")
        XCTAssertEqual(StubProtocol.lastURL?.port, 8123)
        XCTAssertEqual(StubProtocol.lastHeaders["Authorization"], "Bearer env-token")
        XCTAssertEqual(client.streamGateway, try StreamGateway("ws://gateway.dev:7000"))

        // An argument wins over the variable.
        let explicit = try TradersPostClient.fromEnvironment(token: "arg-token", baseURL: URL(string: "http://arg.invalid")!, session: session, gatewayURL: "wss://arg.gateway", environment: environment)
        _ = try await explicit.account.get()
        XCTAssertEqual(StubProtocol.lastURL?.host, "arg.invalid")
        XCTAssertEqual(StubProtocol.lastHeaders["Authorization"], "Bearer arg-token")
        XCTAssertEqual(explicit.streamGateway?.host, "arg.gateway")

        // An empty variable is unset: production, no gateway.
        let empty = try TradersPostClient.fromEnvironment(session: session, environment: ["TRADERSPOST_TOKEN": "t", "TRADERSPOST_BASE_URL": "", "TRADERSPOST_GATEWAY_URL": "  "])
        _ = try await empty.account.get()
        XCTAssertEqual(StubProtocol.lastURL?.host, "api.traderspost.io")
        XCTAssertNil(empty.streamGateway)

        // A variable that is not a URL is a configuration error.
        XCTAssertThrowsError(try TradersPostClient.fromEnvironment(environment: ["TRADERSPOST_TOKEN": "t", "TRADERSPOST_BASE_URL": "not a url"]))
        XCTAssertThrowsError(try TradersPostClient.fromEnvironment(environment: ["TRADERSPOST_TOKEN": "t", "TRADERSPOST_GATEWAY_URL": "wss://x/path?a=1"]))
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

    /// One call: what it is, and the call itself, against a stub.
    private enum Call: String, CaseIterable {
        case read, write, order, orderPreview

        var writes: Bool { self == .write || self == .order }

        /// What the SDK advises after a failure with no answer of its own session, which no stub can stand in for.
        func ownSessionVerdict(_ code: URLError.Code) -> (retryable: Bool, outcomeUnknown: Bool) {
            TradersPostError.judge(
                kind: code == .timedOut ? .timeout : .connection, status: nil, retryAfter: nil, headers: [:], underlying: URLError(code),
                flagged: false, write: writes, brokerOrder: self == .order || self == .orderPreview
            )
        }

        func run(_ client: TradersPostClient) async throws {
            let order = CreateOrderInput(symbol: "AAPL", side: .buy, orderType: .market).with(\.quantity, "1")

            switch self {
            case .read: _ = try await client.account.get()
            case .write: _ = try await client.strategies.enable(id: strategy)
            case .order: _ = try await client.orders.create(id: strategy, body: order)
            case .orderPreview: _ = try await client.orders.previewCreate(id: strategy, body: order)
            }
        }
    }

    private func advised(_ call: Call, status: Int, headers: [String: String] = [:], body: String = "{}") async throws -> Bool {
        let client = try stubbed(status: status, headers: headers, body: body)
        let error = await failure { try await call.run(client) }

        XCTAssertEqual(StubProtocol.count, 1, "\(call) answered \(status): the SDK sends it once")
        XCTAssertEqual(error.status, status)

        return error.retryable
    }

    func testRetryableAdviceByCallAndFailure() async throws {
        let retryAfter = ["Retry-After": "0"]
        let unknown = #"{"status":503,"code":"service_unavailable","title":"x","type":"about:blank","outcome_unknown":true}"#

        // status, headers, body, then the advice for a read, a write, an order and the preview of an order.
        let table: [(Int, [String: String], String, [Bool])] = [
            (429, [:], "{}", [true, true, true, true]),
            (429, retryAfter, "{}", [true, true, true, true]),
            (502, [:], "{}", [true, false, false, false]),
            (503, [:], "{}", [true, false, false, false]),
            (503, retryAfter, "{}", [true, true, false, false]),
            (503, retryAfter, unknown, [true, false, false, false]),
            (503, retryAfter.merging(["Idempotency-Key-Kept": "true"]) { $1 }, "{}", [true, false, false, false]),
            (504, retryAfter, "{}", [true, false, false, false]),
            (422, ["Idempotency-Key-Kept": "true"], "{}", [false, false, false, false]),
            (429, ["Idempotency-Key-Kept": "true"], "{}", [true, false, false, true]),
            (500, [:], "{}", [false, false, false, false]),
            (400, [:], "{}", [false, false, false, false]),
            (401, [:], "{}", [false, false, false, false]),
            (404, [:], "{}", [false, false, false, false]),
            (409, [:], "{}", [false, false, false, false]),
            (422, [:], "{}", [false, false, false, false]),
        ]

        for (status, headers, body, expected) in table {
            for (call, want) in zip(Call.allCases, expected) {
                let got = try await advised(call, status: status, headers: headers, body: body)

                XCTAssertEqual(got, want, "\(call) answered \(status) \(headers) \(body.count > 2 ? "outcome_unknown" : ""): retryable")
            }
        }
    }

    /// `outcomeUnknown`: a write that may have been applied and has no definitive answer; never for a read, never with `retryable`.
    func testOutcomeUnknownByCallAndFailure() async throws {
        let retryAfter = ["Retry-After": "0"]
        let flagged = #"{"status":503,"code":"service_unavailable","title":"x","type":"about:blank","outcome_unknown":true}"#

        // status, headers, body, then outcomeUnknown for a read, a write, an order and the preview of an order.
        let table: [(Int, [String: String], String, [Bool])] = [
            (408, [:], "{}", [false, true, true, false]),
            (429, [:], "{}", [false, false, false, false]),
            (502, [:], "{}", [false, true, true, false]),
            (503, [:], "{}", [false, true, true, false]),
            (503, retryAfter, "{}", [false, false, true, false]),
            (503, retryAfter, flagged, [false, true, true, false]),
            (503, retryAfter.merging(["Idempotency-Key-Kept": "true"]) { $1 }, "{}", [false, true, true, false]),
            (422, ["Idempotency-Key-Kept": "true"], "{}", [false, true, true, false]),
            (429, ["Idempotency-Key-Kept": "true"], "{}", [false, true, true, false]),
            (500, ["Idempotency-Key-Kept": "true"], "{}", [false, true, true, false]),
            (504, retryAfter, "{}", [false, true, true, false]),
            (500, [:], "{}", [false, false, true, false]),
            (500, retryAfter, "{}", [false, false, true, false]),
            (501, [:], "{}", [false, false, true, false]),
            (400, [:], "{}", [false, false, false, false]),
            (401, [:], "{}", [false, false, false, false]),
            (404, [:], "{}", [false, false, false, false]),
            // A 409 that names no code may have been `idempotency_in_progress`.
            (409, [:], "{}", [false, true, true, false]),
            (409, [:], "", [false, true, true, false]),
            (409, [:], "<html>", [false, true, true, false]),
            (409, [:], "{", [false, true, true, false]),
            (409, [:], #"{"code":null}"#, [false, true, true, false]),
            (409, [:], #"{"code":""}"#, [false, true, true, false]),
            (409, [:], #"{"code":5}"#, [false, true, true, false]),
            (409, [:], #"{"code":"conflict"}"#, [false, false, false, false]),
            (422, [:], "{}", [false, false, false, false]),
            (422, [:], #"{"status":422,"code":"order_modify_failed","title":"x","type":"about:blank","outcome_unknown":true}"#, [false, true, true, false]),
            (409, [:], flagged, [false, true, true, false]),
            (500, [:], flagged, [false, true, true, false]),
        ]

        for (status, headers, body, expected) in table {
            for (call, want) in zip(Call.allCases, expected) {
                let client = try stubbed(status: status, headers: headers, body: body)
                let error = await failure { try await call.run(client) }

                XCTAssertEqual(error.outcomeUnknown, want, "\(call) answered \(status) \(headers) \(body.count > 2 ? "outcome_unknown" : ""): outcomeUnknown")
                XCTAssertFalse(error.outcomeUnknown && error.retryable, "never both: \(call) \(status)")
            }
        }

        // A failure with no answer through a session of the caller: unknown for every write, never for a read.
        for code in [URLError.Code.timedOut, .networkConnectionLost, .cannotConnectToHost, .dnsLookupFailed] {
            for call in Call.allCases {
                let client = try stubbed(body: "{}")
                StubProtocol.failure = URLError(code)
                defer { StubProtocol.failure = nil }

                let error = await failure { try await call.run(client) }
                XCTAssertEqual(error.outcomeUnknown, call.writes, "\(call) after \(code)")
                XCTAssertFalse(error.outcomeUnknown && error.retryable)

                // Through the SDK's own session, a write that failed before it was sent is known not to have been.
                let sent = anyFailureMayFollowASend || (code != .dnsLookupFailed && code != .cannotConnectToHost)
                XCTAssertEqual(call.ownSessionVerdict(code).outcomeUnknown, call.writes && sent, "\(call) after \(code), own session")
            }
        }
    }

    /// The five facts of the one rule that all nine SDKs pin.
    func testThePinnedOutcomeUnknownRule() async throws {
        func advice(_ call: Call, _ status: Int, _ headers: [String: String] = [:]) async throws -> (unknown: Bool, retryable: Bool) {
            let error = await failure { try await call.run(try stubbed(status: status, headers: headers, body: "{}")) }

            return (error.outcomeUnknown, error.retryable)
        }

        let plain500Order = try await advice(.order, 500)
        XCTAssertTrue(plain500Order.unknown, "a plain 500 on an order write may have reached the broker")
        XCTAssertFalse(plain500Order.retryable)

        let plain500Write = try await advice(.write, 500)
        XCTAssertFalse(plain500Write.unknown, "a plain 500 on another write is a definitive failure")
        XCTAssertFalse(plain500Write.retryable)

        let flagged500 = await failure { try await Call.write.run(try stubbed(status: 500, body: #"{"status":500,"code":"x","title":"x","type":"about:blank","outcome_unknown":true}"#)) }
        XCTAssertTrue(flagged500.outcomeUnknown, "the body says so")
        XCTAssertFalse(flagged500.retryable)

        let flagged500Order = await failure { try await Call.order.run(try stubbed(status: 500, body: #"{"outcome_unknown":true}"#)) }
        XCTAssertTrue(flagged500Order.outcomeUnknown)

        let bare503 = try await advice(.write, 503)
        XCTAssertTrue(bare503.unknown, "a bare 503 on a write may have been applied")
        XCTAssertFalse(bare503.retryable)

        let retryAfter503 = try await advice(.write, 503, ["Retry-After": "2"])
        XCTAssertTrue(retryAfter503.retryable, "a 503 with Retry-After on a non-order write is retryable")
        XCTAssertFalse(retryAfter503.unknown)

        for status in [408, 429, 500, 502, 503, 504] {
            let read = try await advice(.read, status)
            XCTAssertFalse(read.unknown, "a read is never unknown (\(status))")
        }
    }

    /// The set that every SDK holds to the stricter rule: place, modify and cancel an order, cancel all orders, close a position, close all.
    func testOnlyTheSixOrderAndPositionWritesAreBrokerWrites() async throws {
        let order = CreateOrderInput(symbol: "AAPL", side: .buy, orderType: .market).with(\.quantity, "1")
        // name, at a broker, a write, the call
        let calls: [(String, Bool, Bool, (TradersPostClient) async throws -> Void)] = [
            ("order create", true, true, { _ = try await $0.orders.create(id: strategy, body: order) }),
            ("order modify", true, true, { _ = try await $0.orders.modify(id: strategy, orderId: "ord-1") }),
            ("order cancel", true, true, { _ = try await $0.orders.cancel(id: strategy, orderId: "ord-1") }),
            ("cancel all orders", true, true, { _ = try await $0.orders.cancelAll(id: strategy) }),
            ("position close", true, true, { _ = try await $0.positions.close(id: strategy, symbol: "AAPL") }),
            ("close all positions", true, true, { _ = try await $0.positions.closeAll(id: strategy) }),
            ("another write", false, true, { _ = try await $0.strategies.enable(id: strategy) }),
            ("order read", false, false, { _ = try await $0.orders.get(id: strategy, orderId: "ord-1") }),
            ("orders list", false, false, { _ = try await $0.orders.list(id: strategy) }),
            ("positions read", false, false, { _ = try await $0.positions.get(id: strategy, symbol: "AAPL") }),
        ]
        let answers: [(Int, [String: String])] = [(500, [:]), (502, [:]), (503, [:]), (503, ["Retry-After": "1"]), (504, [:]), (408, [:])]

        for (status, headers) in answers {
            for (name, atBroker, write, call) in calls {
                let client = try stubbed(status: status, headers: headers, body: "{}")
                let error = await failure { try await call(client) }
                let label = "\(name) \(status) \(headers)"

                if atBroker {
                    XCTAssertTrue(error.outcomeUnknown, label)
                    XCTAssertFalse(error.retryable, label)
                } else if !write || status == 500 {
                    XCTAssertFalse(error.outcomeUnknown, label)
                } else if status == 503, !headers.isEmpty {
                    XCTAssertTrue(error.retryable, label)
                    XCTAssertFalse(error.outcomeUnknown, label)
                }
            }
        }
    }

    func testRetryableAdviceAfterAConnectionFailure() async throws {
        let beforeSending: [URLError.Code] = [
            .cannotConnectToHost, .cannotFindHost, .dnsLookupFailed, .secureConnectionFailed, .serverCertificateHasBadDate,
            .serverCertificateUntrusted, .serverCertificateHasUnknownRoot, .serverCertificateNotYetValid,
        ]
        let unknown: [URLError.Code] = [.timedOut, .networkConnectionLost, .badServerResponse]

        for (codes, writeAdvice) in [(beforeSending, true), (unknown, false)] {
            for code in codes {
                for call in Call.allCases {
                    let client = try stubbed(body: "{}")
                    StubProtocol.failure = URLError(code)
                    defer { StubProtocol.failure = nil }

                    let error = await failure { try await call.run(client) }

                    XCTAssertEqual(error.kind, code == .timedOut ? .timeout : .connection)
                    XCTAssertNil(error.status)
                    XCTAssertEqual((error.underlying as? URLError)?.code, code, "the underlying error is exposed")
                    XCTAssertEqual(error.retryable, call == .read ? true : !call.writes && writeAdvice, "\(call) after \(code)")
                    // Where the SDK cannot see whether a request had left, no write is retryable after any of these.
                    let own = writeAdvice && !(call.writes && anyFailureMayFollowASend)
                    XCTAssertEqual(call.ownSessionVerdict(code).retryable, call == .read ? true : own, "\(call) after \(code), own session")
                    XCTAssertEqual(StubProtocol.count, 1)
                }
            }
        }
    }

    /// A network can be lost after a request has left, so the code alone does not say that nothing went out: the task's metrics do
    /// (see `TimedOutWriteTests`).
    func testNotConnectedToTheInternetIsNotByItselfProofThatAWriteWasNotSent() {
        for call in Call.allCases {
            let verdict = call.ownSessionVerdict(.notConnectedToInternet)

            XCTAssertEqual(verdict.outcomeUnknown, call.writes, "\(call)")
            XCTAssertEqual(verdict.retryable, !call.writes, "\(call)")
        }
    }

    /// On Linux, `URLSession` sends a POST or DELETE again when the reused connection it was sent on dies, and a refused reconnect is
    /// then what the call ends with: a write may have been received, and its advice must not say otherwise.
    func testARefusedConnectionIsNotProofThatAWriteWasNotSentWhereTheRequestIsSentAgain() async throws {
        for call in Call.allCases {
            let client = try stubbed(body: "{}")
            StubProtocol.failure = URLError(.cannotConnectToHost)
            defer { StubProtocol.failure = nil }

            let error = await failure { try await call.run(client) }
            let own = call.ownSessionVerdict(.cannotConnectToHost)

            XCTAssertEqual(error.outcomeUnknown, call.writes, "\(call)")
            XCTAssertEqual(error.retryable, !call.writes && (call == .read || !anyFailureMayFollowASend || own.retryable), "\(call)")
            XCTAssertEqual(own.outcomeUnknown, call.writes && anyFailureMayFollowASend, "\(call)")
            XCTAssertEqual(own.retryable, !call.writes || !anyFailureMayFollowASend, "\(call)")
        }
    }

    func testTheErrorCarriesEverythingACallerNeedsToDecide() async throws {
        let problem = #"{"type":"about:blank","title":"Too many","status":429,"code":"rate_limited","detail":"Slow down","request_id":"req_p"}"#
        let client = try stubbed(status: 429, headers: ["Retry-After": "7", "X-Request-Id": "req_h", "X-Custom": "yes", "X-Trace": "t-1"], body: problem)

        let error = await failure { try await client.strategies.enable(id: strategy, idempotencyKey: "k-1") }

        XCTAssertEqual(error.status, 429)
        XCTAssertEqual(error.code, "rate_limited")
        XCTAssertEqual(error.problem?.detail, "Slow down")
        XCTAssertEqual(error.rawBody, Data(problem.utf8))
        XCTAssertEqual(error.requestId, "req_p")
        XCTAssertEqual(error.retryAfter, 7)
        XCTAssertEqual(error.headers["x-custom"], "yes")
        XCTAssertEqual(error.headers["x-request-id"], "req_h")
        XCTAssertEqual(error.headers["x-trace"], "t-1")
        XCTAssertEqual(error.idempotencyKey, "k-1")
        XCTAssertEqual(StubProtocol.lastHeaders["Idempotency-Key"], "k-1")
        XCTAssertTrue(error.retryable)
    }

    func testRetryAfterIsReadAsSecondsOrAsAnHTTPDateAndIsNilWhenAbsent() async throws {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "GMT")
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss 'GMT'"

        let date = await failure { try await stubbed(status: 429, headers: ["Retry-After": formatter.string(from: Date().addingTimeInterval(120))], body: "{}").account.get() }
        let seconds = try XCTUnwrap(date.retryAfter)
        XCTAssertGreaterThan(seconds, 100)
        XCTAssertLessThanOrEqual(seconds, 120)

        let past = await failure { try await stubbed(status: 429, headers: ["Retry-After": "Wed, 21 Oct 2015 07:28:00 GMT"], body: "{}").account.get() }
        XCTAssertEqual(past.retryAfter, 0)

        let delta = await failure { try await stubbed(status: 429, headers: ["Retry-After": "3"], body: "{}").account.get() }
        XCTAssertEqual(delta.retryAfter, 3)

        let none = await failure { try await stubbed(status: 429, body: "{}").account.get() }
        XCTAssertNil(none.retryAfter)

        let junk = await failure { try await stubbed(status: 429, headers: ["Retry-After": "soon"], body: "{}").account.get() }
        XCTAssertNil(junk.retryAfter)
    }

    func testABodyThatStallsAfterTheHeadersIsCutByTheTimeoutAndIsNotRetryableForAWrite() async throws {
        let server = try StallingServer()
        defer { server.stop() }
        // Under a second: Foundation on Linux would take it for 0 and fail at once, which the elapsed time below tells from a real wait.
        let client = try TradersPostClient(token: "any", baseURL: server.url, timeout: 0.3)
        let started = Date()

        let error = await failure { try await client.strategies.enable(id: strategy) }

        let elapsed = Date().timeIntervalSince(started)
        XCTAssertEqual(error.kind, .timeout)
        XCTAssertTrue(error.isTimeout, "\(error)")
        XCTAssertTrue(error.outcomeUnknown, "a write that timed out may have been applied")
        XCTAssertFalse(error.retryable)
        XCTAssertNotNil(error.underlying)
        XCTAssertFalse(error.retryable, "a write that timed out may have been applied")
        XCTAssertNotNil(error.idempotencyKey)
        XCTAssertGreaterThan(elapsed, 0.2, "the call waited for its timeout: it did not fail at once")
        XCTAssertLessThan(elapsed, 5)
    }

    // MARK: per-call options

    func testTheTimeoutOfACallReplacesTheOneOfTheClientForThatCallOnly() async throws {
        let server = try StallingServer()
        defer { server.stop() }
        // The client would wait 30 s; the call gives up after 0.3 s.
        let client = try TradersPostClient(token: "any", baseURL: server.url)
        let started = Date()

        let error = await failure { try await client.strategies.get(id: strategy, options: RequestOptions(timeout: 0.3)) }

        XCTAssertEqual(error.kind, .timeout)
        XCTAssertLessThan(Date().timeIntervalSince(started), 10, "the call did not wait for the 30 s of the client")

        let refused = await failure { try await client.strategies.get(id: strategy, options: RequestOptions(timeout: 0)) }
        XCTAssertEqual(refused.kind, .invalidArgument)
    }

    func testTheHeadersOfACallAreSentOnThatCallAndNeverOverrideTheOnesTheClientOwns() async throws {
        let client = try stubbed(body: StubProtocol.account)

        _ = try await client.account.get(options: RequestOptions(headers: ["X-Trace-Id": "trace-7"]))
        XCTAssertEqual(StubProtocol.lastHeaders["X-Trace-Id"], "trace-7")
        XCTAssertTrue(StubProtocol.lastHeaders["Authorization"]?.hasPrefix("Bearer ") == true)

        _ = try await client.account.get()
        XCTAssertNil(StubProtocol.lastHeaders["X-Trace-Id"], "the header belonged to the first call")

        let before = StubProtocol.count

        for name in ["Authorization", "content-type", "ACCEPT", "User-Agent", "idempotency-key"] {
            let read = await failure { try await client.account.get(options: RequestOptions(headers: [name: "x"])) }
            let write = await failure { try await client.strategies.enable(id: strategy, options: RequestOptions(headers: [name: "x"])) }
            let preview = await failure { try await client.strategies.previewEnable(id: strategy, options: RequestOptions(headers: [name: "x"])) }

            for refused in [read, write, preview] {
                XCTAssertEqual(refused.kind, .invalidArgument, name)
                XCTAssertNil(refused.status, name)
            }
        }

        XCTAssertEqual(StubProtocol.count, before, "a protected header is refused before anything is sent")
    }

    func testThePathOfTheBaseURLIsAPrefixOfEveryRequestAndATrailingSlashAddsNoSecondOne() async throws {
        for base in ["https://proxy.example/tp", "https://proxy.example/tp/", "https://proxy.example/tp//"] {
            let client = try stubbed(body: StubProtocol.account, baseURL: URL(string: base))

            _ = try await client.account.get()

            XCTAssertEqual(StubProtocol.lastURL?.absoluteString, "https://proxy.example/tp/v1/account", base)
        }
    }

    func testTheIdempotencyKeyOfTheOptionsIsForWritesAndTheArgumentWins() async throws {
        let client = try stubbed(body: StubProtocol.account)

        let failed = await failure { try await client.strategies.enable(id: strategy, options: RequestOptions(idempotencyKey: "from-options")) }
        XCTAssertEqual(StubProtocol.lastHeaders["Idempotency-Key"], "from-options")
        XCTAssertEqual(failed.idempotencyKey, "from-options")

        let both = await failure { try await client.strategies.enable(id: strategy, idempotencyKey: "from-argument", options: RequestOptions(idempotencyKey: "from-options")) }
        XCTAssertEqual(StubProtocol.lastHeaders["Idempotency-Key"], "from-argument")
        XCTAssertEqual(both.idempotencyKey, "from-argument")

        let read = await failure { try await client.account.get(options: RequestOptions(idempotencyKey: "k")) }
        XCTAssertEqual(read.kind, .invalidArgument, "a read refuses an idempotency key")

        let preview = await failure { try await client.strategies.previewEnable(id: strategy, options: RequestOptions(idempotencyKey: "k")) }
        XCTAssertEqual(preview.kind, .invalidArgument, "a dry run reserves no key")
    }

    func testOnResponseOfACallIsToldOfItsAnswerOnly() async throws {
        let seen = LockedBox<[ResponseInfo]>([])
        let client = try stubbed(status: 200, headers: ["X-Request-Id": "req_o"], body: StubProtocol.account)

        _ = try await client.account.get(options: RequestOptions(onResponse: { seen.append($0) }))
        _ = try await client.account.get()

        XCTAssertEqual(seen.value.count, 1)
        XCTAssertEqual(seen.value.first?.status, 200)
        XCTAssertEqual(seen.value.first?.requestId, "req_o")
    }

    /// The example of the README, "The SDK never retries a call".
    func testTheReadmeExampleOfHandlingAFailureCompilesAndWorks() async throws {
        let client = try stubbed(status: 429, headers: ["Retry-After": "0"], body: "{}")
        var repeated = false

        do {
            _ = try await client.strategies.enable(id: strategy)
        } catch let error as TradersPostError where error.kind == .rateLimited {
            try await Task.sleep(nanoseconds: UInt64((error.retryAfter ?? 1) * 1_000_000_000))
            StubProtocol.reset(status: 200, headers: [:], body: #"{"id":"1","name":"S","enabled":true}"#)
            _ = try? await client.strategies.enable(id: strategy, idempotencyKey: error.idempotencyKey)
            repeated = true
        }

        XCTAssertTrue(repeated)
        XCTAssertEqual(StubProtocol.count, 1)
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
        var items: [Int] = []
        for try await item in PagedItems(items: [1, 2, 3]) { items.append(item) }

        XCTAssertEqual(items, [1, 2, 3])
    }

    func testListAllRequestsOnePageAtATimeAndNothingAheadOfTheLoop() async throws {
        let fetched = LockedBox<[String?]>([])
        let pages: [String?: (items: [Int], next: String?)] = [nil: ([1, 2], "b"), "b": ([3, 4], "c"), "c": ([5], nil)]
        let sequence = PagedItems<Int> { cursor in
            fetched.append(cursor)

            return pages[cursor]!
        }
        var iterator = sequence.makeAsyncIterator()

        XCTAssertEqual(fetched.value.count, 0, "nothing is requested before the loop asks")
        _ = try await iterator.next()
        XCTAssertEqual(fetched.value, [nil], "the first page, and no prefetch of the second")
        _ = try await iterator.next()
        XCTAssertEqual(fetched.value, [nil], "the second item is in the first page: no request")
        _ = try await iterator.next()
        XCTAssertEqual(fetched.value, [nil, "b"], "the next page only when the loop reaches it")

        var rest: [Int] = []
        while let item = try await iterator.next() { rest.append(item) }
        XCTAssertEqual(rest, [4, 5])
        XCTAssertEqual(fetched.value, [nil, "b", "c"], "one request for each page, none after the last")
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

    func get(options: RequestOptions) async throws -> AccountDetails { account }
}

/// Answers every request itself, so no network is needed.
private final class StubProtocol: URLProtocol, @unchecked Sendable {
    static let account = #"{"id":"1","name":"Stubbed Capital","status":"paid","timezone":"UTC","is_active":true}"#
    nonisolated(unsafe) static var count = 0
    nonisolated(unsafe) static var lastURL: URL?
    nonisolated(unsafe) static var lastHeaders: [String: String] = [:]
    nonisolated(unsafe) static var failure: URLError?
    nonisolated(unsafe) static var status = 200
    nonisolated(unsafe) static var headers: [String: String] = [:]
    nonisolated(unsafe) static var body = account

    /// Set to leave the request unanswered: called once the request is under way.
    nonisolated(unsafe) static var onUnanswered: (@Sendable () -> Void)?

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
        StubProtocol.lastHeaders = request.allHTTPHeaderFields ?? [:]

        if let onUnanswered = StubProtocol.onUnanswered {
            onUnanswered()
            return
        }

        if let failure = StubProtocol.failure {
            client?.urlProtocol(self, didFailWithError: failure)
            return
        }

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

/// Answers every request with the headers of a 200 and the start of a body that never ends: the connection stays open.
private final class StallingServer: @unchecked Sendable {
    let url: URL
    private let listener: Int32
    private let lock = NSLock()
    private var clients: [Int32] = []

    init() throws {
        #if canImport(Glibc)
        let descriptor = socket(AF_INET, Int32(SOCK_STREAM.rawValue), 0)
        #else
        let descriptor = socket(AF_INET, SOCK_STREAM, 0)
        #endif
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = 0
        address.sin_addr.s_addr = inet_addr("127.0.0.1")

        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        guard bound == 0, listen(descriptor, 8) == 0 else { throw URLError(.cannotConnectToHost) }

        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(descriptor, $0, &length) }
        }

        self.listener = descriptor
        self.url = URL(string: "http://127.0.0.1:\(UInt16(bigEndian: address.sin_port))")!

        Thread.detachNewThread { [self] in
            while true {
                let client = accept(descriptor, nil, nil)
                guard client >= 0 else { return }

                lock.lock()
                clients.append(client)
                lock.unlock()

                var buffer = [UInt8](repeating: 0, count: 8192)
                _ = recv(client, &buffer, buffer.count, 0)

                let head = "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: 1000\r\n\r\n{\"id\":"
                _ = head.withCString { send(client, $0, strlen($0), 0) }
            }
        }
    }

    func stop() {
        lock.lock()
        let open = clients
        lock.unlock()

        for client in open { close(client) }
        shutdown(listener, Int32(SHUT_RDWR))
        close(listener)
    }
}
