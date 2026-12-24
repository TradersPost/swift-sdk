import XCTest
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import TradersPost

// What must never happen with an order, a key, a token or a ticket, against a server inside the test process.

final class SafetyTests: XCTestCase {
    private let id = "00000000-0000-4000-8000-000000000001"

    private func client(_ stub: OAuthStub, timeout: TimeInterval = 10) throws -> TradersPostClient {
        try TradersPostClient(token: "t", baseURL: URL(string: stub.url)!, timeout: timeout)
    }

    func testAPlusInAFilterIsNotReadAsASpace() async throws {
        let stub = try OAuthStub(status: 404, body: "{}")
        defer { stub.stop() }
        let client = try client(stub)

        _ = await failure { _ = try await client.signals.list(dateRange: .custom, start: "2026-01-31T09:30:00+01:00", end: "2026-01-31T16:00:00+01:00") }

        let path = stub.last?.path ?? ""
        XCTAssertTrue(path.contains("start=2026-01-31T09:30:00%2B01:00"), path)
        XCTAssertTrue(path.contains("end=2026-01-31T16:00:00%2B01:00"), path)
    }

    private func failure(_ call: () async throws -> Void) async -> TradersPostError? {
        do {
            try await call()
            XCTFail("expected an error")
        } catch let error as TradersPostError {
            return error
        } catch {
            XCTFail("expected a TradersPostError, got \(error)")
        }

        return nil
    }

    func testNoRedirectIsFollowedByARequest() async throws {
        for status in [301, 302, 303, 307, 308] {
            let target = try OAuthStub(status: 200, body: "{}")
            defer { target.stop() }
            let redirecting = try OAuthStub(status: status, headers: ["Location": target.url + "/elsewhere"])
            defer { redirecting.stop() }
            let client = try client(redirecting)

            let write = await failure { _ = try await client.orders.create(id: self.id, body: CreateOrderInput(symbol: "AAPL", side: .buy, orderType: .market)) }
            let read = await failure { _ = try await client.account.get() }

            XCTAssertEqual(write?.status, status)
            XCTAssertEqual(read?.status, status)
            XCTAssertEqual(redirecting.count, 2)
            XCTAssertEqual(target.count, 0, "\(status): the redirect was followed, with the token")
        }
    }

    func testARefusedRedirectIsNotAnAnswerThatWasCutOff() async throws {
        let stub = try OAuthStub(status: 301, body: "<html>Moved</html>", headers: ["Location": "https://api.example/v1", "Content-Type": "text/html"])
        defer { stub.stop() }
        let client = try client(stub)

        let error = await failure { _ = try await client.orders.cancel(id: "5d1a7c93-0b8e-4a26-b7f4-6e3c9d02a148", orderId: "o1") }

        XCTAssertEqual(error?.status, 301)
        XCTAssertEqual(error?.outcomeUnknown, false)
        XCTAssertEqual(error?.message.contains("cut off"), false, error?.message ?? "")
    }

    func testNoRedirectStatusIsReadAsACutOffAnswerWithOrWithoutALocation() async throws {
        for status in [301, 302, 303, 304, 307, 308] {
            for location in [["Location": "https://api.example/v1"], [:]] {
                let stub = try OAuthStub(status: status, body: "<html>Moved</html>", headers: location.merging(["Content-Type": "text/html"]) { first, _ in first })
                defer { stub.stop() }
                let client = try client(stub)

                let create = await failure { _ = try await client.orders.create(id: self.id, body: CreateOrderInput(symbol: "AAPL", side: .buy, orderType: .market)) }
                let cancel = await failure { _ = try await client.orders.cancel(id: self.id, orderId: "o1") }

                for error in [create, cancel] {
                    XCTAssertEqual(error?.status, status, "\(location)")
                    XCTAssertEqual(error?.outcomeUnknown, false, "\(status) \(location)")
                    XCTAssertEqual(error?.message.contains("cut off"), false, error?.message ?? "")
                }
            }
        }
    }

    func testA401ThatChallengesIsAnAnswerAndNotAWait() async throws {
        let stub = try OAuthStub(status: 401, headers: ["WWW-Authenticate": #"Bearer realm="api", error="invalid_token""#])
        defer { stub.stop() }
        let client = try client(stub)

        let error = await failure { _ = try await client.account.get() }

        XCTAssertEqual(error?.kind, .authentication)
    }

    func testAHugeTimeoutIsNotAnImmediateOneAndAnInfiniteOneIsRefused() async throws {
        let stub = try OAuthStub(status: 404, body: "{}")
        defer { stub.stop() }

        for timeout in [TimeInterval.infinity, .nan] {
            XCTAssertThrowsError(try client(stub, timeout: timeout)) { XCTAssertEqual(($0 as? TradersPostError)?.kind, .configuration) }
        }

        for timeout in [TimeInterval.greatestFiniteMagnitude, 1e19] {
            let client = try client(stub, timeout: timeout)
            let error = await failure { _ = try await client.account.get() }

            XCTAssertEqual(error?.kind, .notFound, "\(timeout)")
        }
    }

    func testAnEmptyAnswerToAReadIsAnError() async throws {
        for body in ["", "null"] {
            let stub = try OAuthStub(status: 200, body: body, headers: ["Content-Type": "application/json"])
            defer { stub.stop() }
            let client = try client(stub)

            let error = await failure { _ = try await client.account.get() }

            XCTAssertEqual(error?.kind, .decoding, "\"\(body)\"")
        }
    }

    func testAnEmptyIdempotencyKeyIsReplacedByAUUID() async throws {
        let stub = try OAuthStub(status: 404, body: "{}")
        defer { stub.stop() }
        let client = try client(stub)

        for (argument, options) in [("", nil), ("  ", nil), (nil, RequestOptions(idempotencyKey: ""))] as [(String?, RequestOptions?)] {
            let error = await failure { _ = try await client.strategies.enable(id: self.id, idempotencyKey: argument, options: options) }
            let sent = stub.last?.headers["idempotency-key"] ?? ""

            XCTAssertNotNil(UUID(uuidString: sent), "sent \"\(sent)\"")
            XCTAssertEqual(error?.idempotencyKey, sent)
        }

        _ = await failure { _ = try await client.strategies.enable(id: self.id, idempotencyKey: "", options: RequestOptions(idempotencyKey: "from-options")) }
        XCTAssertEqual(stub.last?.headers["idempotency-key"], "from-options")
    }

    func testAnIdThatWouldNameAnotherRouteIsRefusedWithNothingSent() async throws {
        let stub = try OAuthStub(status: 200, body: "{}")
        defer { stub.stop() }
        let client = try client(stub)

        for bad in ["", ".", ".."] {
            let calls: [() async throws -> Void] = [
                { _ = try await client.brokers.get(id: bad) },
                { _ = try await client.orders.cancel(id: bad, orderId: "o-1") },
                { _ = try await client.orders.cancel(id: self.id, orderId: bad) },
                { _ = try await client.orders.previewCreate(id: bad, body: CreateOrderInput(symbol: "AAPL", side: .buy, orderType: .market)) },
                { for try await _ in client.orders.listAll(id: bad) {} },
            ]

            for call in calls {
                let error = await failure(call)
                XCTAssertEqual(error?.kind, .invalidArgument, "\"\(bad)\"")
                XCTAssertEqual(error?.outcomeUnknown, false)
            }
        }

        XCTAssertEqual(stub.count, 0)

        // A slash is part of the id, not of the route.
        _ = try? await client.brokers.get(id: "../account")
        XCTAssertEqual(stub.last?.path, "/v1/brokers/..%2Faccount")
    }

    func testTheWebSocketHandshakeFollowsNoRedirectWithItsTicket() async throws {
        let target = try OAuthStub(status: 200)
        defer { target.stop() }
        let redirecting = try OAuthStub(status: 302, headers: ["Location": target.url + "/stream"])
        defer { redirecting.stop() }
        let url = URL(string: redirecting.url.replacingOccurrences(of: "http://", with: "ws://") + "/stream/market")!
        let request = StreamConnectRequest(url: url, subprotocol: "traderspost.v1", ticket: "ticket")

        #if canImport(Darwin)
        let transport: any StreamTransport = URLSessionStreamTransport()
        #else
        let transport: any StreamTransport = NIOStreamTransport()
        #endif

        do {
            _ = try await transport.connect(request)
            XCTFail("expected the handshake to fail")
        } catch let refused as StreamHandshakeFailure {
            XCTAssertEqual(refused.status, 302)
        }

        XCTAssertEqual(target.count, 0)
    }
}

/// The SDK's own session keeps nothing: an answer of one call is never the answer of the next, and no cookie travels.
final class NothingIsKeptTests: XCTestCase {
    private func client(_ stub: OAuthStub) throws -> TradersPostClient {
        try TradersPostClient(token: "t", baseURL: URL(string: stub.url)!, timeout: 10)
    }

    func testAnAnswerThatMayBeCachedIsAskedForAgain() async throws {
        let cacheable = [
            (200, ["Content-Type": "application/json", "Cache-Control": "public, max-age=600"]),
            (301, ["Location": "/elsewhere", "Cache-Control": "max-age=600"]),
            (308, ["Location": "/elsewhere"]),
        ]

        for (status, headers) in cacheable {
            let stub = try OAuthStub(status: status, body: "{}", headers: headers)
            defer { stub.stop() }
            let client = try client(stub)

            _ = try? await client.account.get()
            _ = try? await client.account.get()

            XCTAssertEqual(stub.count, 2, "\(status)")
        }
    }

    func testNoCookieIsSentOrStored() async throws {
        try await sendsNoCookie { stub in
            let client = try self.client(stub)

            for _ in 0..<2 {
                _ = try? await client.account.get()
                XCTAssertNil(stub.last?.headers["cookie"])
            }

            // The request a stream makes for its ticket has a session of its own.
            _ = try? await { for try await _ in client.stream(.market, subscriptions: [.quotes(["AAPL"])]) { break } }()
            XCTAssertNil(stub.last?.headers["cookie"])
        }
    }

    // The WebSocket transport of the Apple platforms, when it is given no configuration.
    #if !canImport(FoundationNetworking)
    func testTheSocketsOfTheStreamSendNoCookieAndStoreNone() async throws {
        try await sendsNoCookie { stub in
            let url = try XCTUnwrap(URL(string: stub.url.replacingOccurrences(of: "http", with: "ws")))

            for _ in 0..<2 {
                _ = try? await URLSessionStreamTransport().connect(StreamConnectRequest(url: url, subprotocol: "traderspost.v1", ticket: "t"))
                XCTAssertNil(stub.last?.headers["cookie"])
            }
        }
    }
    #endif

    /// Runs `calls` against a server that sets a cookie, while the app has one of its own for the same host.
    private func sendsNoCookie(_ calls: (OAuthStub) async throws -> Void) async throws {
        let stub = try OAuthStub(status: 200, body: "{}", headers: ["Content-Type": "application/json", "Set-Cookie": "set_by_an_answer=1; Path=/; Max-Age=600"])
        defer { stub.stop() }

        let mine = try XCTUnwrap(HTTPCookie(properties: [.name: "of_the_app", .value: "1", .domain: "127.0.0.1", .path: "/"]))
        HTTPCookieStorage.shared.setCookie(mine)
        defer { HTTPCookieStorage.shared.deleteCookie(mine) }

        try await calls(stub)
        XCTAssertGreaterThan(stub.count, 0)

        let stored = HTTPCookieStorage.shared.cookies?.filter { $0.name == "set_by_an_answer" } ?? []
        XCTAssertEqual(stored.count, 0)
        stored.forEach(HTTPCookieStorage.shared.deleteCookie)
    }
}
