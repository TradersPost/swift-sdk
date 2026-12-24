import XCTest
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import NIOCore
import NIOPosix
@testable import TradersPost

/// Answers from memory, and keeps the `Authorization` of each request.
private final class Answering: URLProtocol, @unchecked Sendable {
    static let lock = NSLock()
    nonisolated(unsafe) static var seen: [String] = []

    static func authorizations() -> [String] {
        lock.lock()
        defer { lock.unlock() }

        return seen
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        Self.lock.lock()
        Self.seen.append(request.value(forHTTPHeaderField: "Authorization") ?? "")
        Self.lock.unlock()

        let response = HTTPURLResponse(url: request.url!, statusCode: 404, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "application/problem+json"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(#"{"type":"about:blank","title":"x","status":404,"code":"not_found"}"#.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
}

private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0

    func next() -> Int {
        lock.lock()
        defer { lock.unlock() }
        count += 1

        return count
    }
}

/// Fails every request the way a certificate that is not trusted does.
private final class Untrusted: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        client?.urlProtocol(self, didFailWithError: URLError(.serverCertificateUntrusted))
    }
}

final class UnsendableTests: XCTestCase {
    func testAKeyOrAHeaderValueThatCannotBeSentIsRefusedBeforeAnythingIsSent() async throws {
        let stub = try OAuthStub(status: 200, body: "{}")
        defer { stub.stop() }
        let client = try TradersPostClient(token: "t", baseURL: URL(string: stub.url)!)
        let refused: [(String, () async throws -> Void)] = [
            ("a key with a line break", { _ = try await client.strategies.enable(id: "s", idempotencyKey: "a\r\nb") }),
            ("a key of the options with a line break", { _ = try await client.strategies.enable(id: "s", options: RequestOptions(idempotencyKey: "a\nb")) }),
            ("a key that is not ASCII", { _ = try await client.strategies.enable(id: "s", idempotencyKey: "clé") }),
            ("a header with a NUL", { _ = try await client.strategies.enable(id: "s", options: RequestOptions(headers: ["X-Trace": "a\u{0}b"])) }),
        ]

        for (name, call) in refused {
            do {
                try await call()
                XCTFail("\(name) was accepted")
            } catch let error as TradersPostError {
                XCTAssertEqual(error.kind, .invalidArgument, "\(name): \(error)")
                XCTAssertFalse(error.outcomeUnknown, name)
            }
        }

        XCTAssertEqual(stub.count, 0, "nothing was sent")
    }

    func testAHostHeaderOfTheCallerIsRefused() async throws {
        let stub = try OAuthStub(status: 200, body: "{}")
        defer { stub.stop() }
        let client = try TradersPostClient(token: "t", baseURL: URL(string: stub.url)!)

        do {
            _ = try await client.account.get(options: RequestOptions(headers: ["hOsT": "evil.example.test"]))
            XCTFail("a Host header was accepted")
        } catch let error as TradersPostError {
            XCTAssertEqual(error.kind, .invalidArgument, "\(error)")
        }

        XCTAssertEqual(stub.count, 0, "nothing was sent")
    }

    func testAnAnswerThatBeganAndWasCutOffIsNotCalledNoAnswer() throws {
        let response = try XCTUnwrap(HTTPURLResponse(url: URL(string: "http://localhost/")!, statusCode: 200, httpVersion: nil, headerFields: nil))

        for code in [URLError.Code.networkConnectionLost, .timedOut] {
            let error = TradersPostError(ErrorResponse.error(200, Data("{".utf8), response, URLError(code)), write: true)

            XCTAssertEqual(error.status, 200)
            XCTAssertTrue(error.message.hasPrefix("No whole answer arrived from the API"), error.message)
        }
    }

    func testAHeaderThatIsNotPrintableASCIIIsRefusedRatherThanCutShort() async throws {
        let stub = try OAuthStub(status: 200, body: "{}")
        defer { stub.stop() }
        let address = URL(string: stub.url)!
        let provided = try TradersPostClient(tokenProvider: { "secr\u{e9}t" }, baseURL: address)
        let client = try TradersPostClient(token: "t", baseURL: address)
        let refused: [(TradersPostError.Kind, () async throws -> Void)] = [
            (.configuration, { _ = try TradersPostClient(token: "secr\u{e9}t") }),
            (.configuration, { _ = try TradersPostClient(token: "t", userAgentSuffix: "caf\u{e9}/1") }),
            (.configuration, { _ = try await provided.account.get() }),
            (.invalidArgument, { _ = try await client.account.get(options: RequestOptions(headers: ["X-Trace": "a\u{2013}b"])) }),
        ]

        for (kind, call) in refused {
            do {
                try await call()
                XCTFail("a value that is not ASCII was accepted")
            } catch let error as TradersPostError {
                XCTAssertEqual(error.kind, kind, "\(error)")
                XCTAssertFalse("\(error)".contains("secr\u{e9}t"))
            }
        }

        XCTAssertEqual(stub.count, 0, "nothing was sent")
    }

    func testATokenOrAUserAgentSuffixThatCannotBeSentIsRefused() {
        for make in [{ try TradersPostClient(token: "se\ncret") }, { try TradersPostClient(token: "t", userAgentSuffix: "app\r\n1") }] {
            XCTAssertThrowsError(try make()) { error in
                XCTAssertEqual((error as? TradersPostError)?.kind, .configuration)
                XCTAssertFalse("\(error)".contains("cret"))
            }
        }
    }

    func testABaseURLWithoutAnHTTPSchemeAndAHostIsRefused() {
        for address in ["api.example.test", "localhost:8080", "ftp://api.example.test", "https:///v1", "/v1"] {
            XCTAssertThrowsError(try TradersPostClient(token: "t", baseURL: URL(string: address)!), address) { error in
                XCTAssertEqual((error as? TradersPostError)?.kind, .configuration, address)
            }
        }

        XCTAssertNoThrow(try TradersPostClient(token: "t", baseURL: URL(string: "HTTP://127.0.0.1:8080/api/")!))
    }

    /// Only the SDK's own session is believed about what it never sent.
    func testAWriteThatMetAnUntrustedCertificateInTheCallersSessionIsOfUnknownOutcome() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [Untrusted.self]
        let client = try TradersPostClient(token: "t", session: URLSession(configuration: configuration))

        do {
            _ = try await client.strategies.enable(id: "s")
            XCTFail("expected a failure")
        } catch let error as TradersPostError {
            XCTAssertEqual(error.kind, .connection, "\(error)")
            XCTAssertTrue(error.outcomeUnknown, "\(error)")
        }
    }
}

#if !canImport(FoundationNetworking)
// Foundation on Linux tells nothing about how far a request got, so a timeout there stays an unknown outcome.
final class TimedOutWriteTests: XCTestCase {
    private func failure(_ address: String) async throws -> TradersPostError? {
        let client = try TradersPostClient(token: "t", baseURL: URL(string: address)!, timeout: 0.5)

        do {
            _ = try await client.strategies.enable(id: "s")
            XCTFail("expected a failure")

            return nil
        } catch let error as TradersPostError {
            return error
        }
    }

    func testAWriteWhoseConnectionNeverOpensIsKnownNotToHaveBeenSent() async throws {
        // An address nothing answers on. A network without a route to it refuses at once, which is as much not sent.
        let error = try await failure("http://10.255.255.1")

        XCTAssertEqual(error?.outcomeUnknown, false, "\(String(describing: error))")
    }

    func testAWriteThatWasSentAndNeverAnsweredStaysAnUnknownOutcome() async throws {
        let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
        let silent = try await ServerBootstrap(group: group).bind(host: "127.0.0.1", port: 0).get()
        let port = try XCTUnwrap(silent.localAddress?.port)

        let error = try await failure("http://127.0.0.1:\(port)")

        XCTAssertEqual(error?.kind, .timeout, "\(String(describing: error))")
        XCTAssertEqual(error?.outcomeUnknown, true, "\(String(describing: error))")

        try await silent.close()
        try await group.shutdownGracefully()
    }
}
#endif

final class SecretsInModelsTests: XCTestCase {
    private func printed(_ value: Any) -> String {
        var dumped = ""
        dump(value, to: &dumped)

        return "\(value) \(String(reflecting: value)) \(dumped)"
    }

    func testAWebhookAddressAndAStreamTicketAreNotInTheTextOfTheirModels() {
        let webhook = WebhookUrl(webhookId: "w-1", url: "https://webhooks.example.test/trading/webhook/s3cret")
        let endpoint = StreamingEndpoint(url: "wss://stream.example.test/stream/market", ticket: "t1cket", expiresAt: Date(timeIntervalSince1970: 0))

        for text in [printed(webhook), printed([webhook])] {
            XCTAssertFalse(text.contains("s3cret"), text)
            XCTAssertTrue(text.contains("w-1"), text)
        }

        for text in [printed(endpoint), printed([endpoint])] {
            XCTAssertFalse(text.contains("t1cket"), text)
            XCTAssertTrue(text.contains("stream.example.test"), text)
        }

        XCTAssertEqual(webhook.url.hasSuffix("s3cret"), true)
        XCTAssertEqual(endpoint.ticket, "t1cket")
    }
}

final class AddressAndHeaderTests: XCTestCase {
    private func text(_ make: () throws -> Any) -> String {
        do {
            _ = try make()
            XCTFail("it was accepted")

            return ""
        } catch {
            XCTAssertEqual((error as? TradersPostError)?.kind, .configuration, "\(error)")

            return "\(error) \(String(reflecting: error))"
        }
    }

    func testARefusedGatewayURLIsNotInTheError() {
        XCTAssertFalse(text { try StreamGateway("wss://user:s3cret@stream.example.test") }.contains("s3cret"))
        XCTAssertFalse(text { try StreamGateway("wss://stream.example.test?key=s3cret") }.contains("s3cret"))
    }

    func testABaseURLWithCredentialsIsRefusedWithoutSayingThem() {
        XCTAssertFalse(text { try TradersPostClient(token: "t", baseURL: URL(string: "https://user:s3cret@api.example.test")!) }.contains("s3cret"))
    }

    func testAnOAuthBaseURLWithAQueryOrAFragmentIsRefused() {
        for base in ["https://api.example.test?a=b", "https://api.example.test#a", "https://api.example.test/?"] {
            XCTAssertThrowsError(try OAuth(OAuthConfig(baseURL: base, clientID: "app-1")), base)
        }
    }

    /// Foundation leaves a body as it came when `Content-Encoding` is a list (`identity, gzip`), so no compression is asked for.
    func testNoCompressedAnswerIsAskedFor() async throws {
        let stub = try OAuthStub(status: 200, body: "{}")
        defer { stub.stop() }

        _ = try? await TradersPostClient(token: "t", baseURL: URL(string: stub.url)!).account.get()
        XCTAssertEqual(stub.last?.headers["accept-encoding"], "identity")

        _ = try? await OAuth(OAuthConfig(baseURL: stub.url, clientID: "app-1")).discover()
        XCTAssertEqual(stub.count, 2)
        XCTAssertEqual(stub.last?.headers["accept-encoding"], "identity")
    }

    func testARetryAfterDateOnARefusedHandshakeIsRead() async throws {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "GMT")
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss 'GMT'"
        let stub = try OAuthStub(status: 503, headers: ["Retry-After": formatter.string(from: Date().addingTimeInterval(120))])
        defer { stub.stop() }
        let url = URL(string: stub.url.replacingOccurrences(of: "http://", with: "ws://") + "/stream/market")!

        #if canImport(FoundationNetworking)
        let transport = NIOStreamTransport()
        #else
        let transport = URLSessionStreamTransport()
        #endif

        do {
            _ = try await transport.connect(StreamConnectRequest(url: url, subprotocol: "traderspost.v1", ticket: "t"))
            XCTFail("expected the 503")
        } catch let refused as StreamHandshakeFailure {
            XCTAssertEqual(refused.status, 503)
            XCTAssertEqual(refused.retryAfter ?? 0, 120, accuracy: 10)
        }
    }
}

final class SdkFixesTests: XCTestCase {
    private func session() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [Answering.self]
        Answering.lock.lock()
        Answering.seen = []
        Answering.lock.unlock()

        return URLSession(configuration: configuration)
    }

    func testATokenProviderIsAskedBeforeEveryRequest() async throws {
        let calls = Counter()
        let client = try TradersPostClient(tokenProvider: { "secret-\(calls.next())" }, session: session())

        _ = try? await client.account.get()
        _ = try? await client.account.get()

        XCTAssertEqual(Answering.authorizations(), ["Bearer secret-1", "Bearer secret-2"])
    }

    func testAFixedTokenDoesNotShowInADump() throws {
        var text = ""
        dump(try TradersPostClient(token: "secret-token"), to: &text)

        XCTAssertFalse(text.contains("secret-token"), text)
    }

    func testAProviderThatFailsOrAnswersNothingFailsTheWriteBeforeAnythingIsSent() async throws {
        let providers: [TokenProvider] = [{ throw CocoaError(.fileNoSuchFile) }, { "  " }, { "secret\u{1}value" }]

        for provider in providers {
            let client = try TradersPostClient(tokenProvider: provider, session: session())

            do {
                _ = try await client.strategies.enable(id: "s")
                XCTFail("expected a failure")
            } catch let error as TradersPostError {
                XCTAssertEqual(error.kind, .configuration)
                XCTAssertFalse(error.outcomeUnknown)
                XCTAssertFalse(error.retryable)
                XCTAssertFalse("\(error) \(String(reflecting: error))".contains("secret"))
            }

            XCTAssertEqual(Answering.authorizations(), [], "nothing was sent")
        }
    }

    func testAnUnsetMemberOfAnOrderIsLeftOutOfTheBody() throws {
        var order = CreateOrderInput(symbol: "AAPL", side: .buy, orderType: .market)
        order.limitPrice = nil
        let body = String(decoding: try CodableHelper().jsonEncoder.encode(order), as: UTF8.self)

        XCTAssertFalse(body.contains("null") || body.contains("limit_price"), body)
    }

    func testExactlyOneOfATokenAndAProvider() {
        XCTAssertThrowsError(try TradersPostClient(token: "t", tokenProvider: { "t" })) { error in
            XCTAssertEqual((error as? TradersPostError)?.kind, .configuration)
        }
    }

    func testTheOAuthHelpersTakeTheTrustedCertificatesOfTheClient() throws {
        let certificate = try TrustedCertificates(der: [Data([0x30, 0x00])])

        #if canImport(Security)
        XCTAssertNoThrow(try OAuth(OAuthConfig(trustedCertificates: certificate)))
        #else
        XCTAssertThrowsError(try OAuth(OAuthConfig(trustedCertificates: certificate))) { error in
            XCTAssertEqual((error as? TradersPostError)?.kind, .configuration)
        }
        #endif

        XCTAssertThrowsError(try OAuth(OAuthConfig(session: URLSession.shared, trustedCertificates: certificate)))
    }
}

final class StreamSessionAnswerTests: XCTestCase {
    private func session(padding: Int) -> String {
        let pad = String(repeating: "a", count: padding)

        return #"{"subprotocol":"traderspost.v1","endpoints":{},"accounts":[],"limits":{"max_connections":2,"max_subscriptions":25,"max_symbols":100,"max_message_bytes":16384},"pad":"\#(pad)"}"#
    }

    private func open(_ stub: OAuthStub) async throws -> StreamingSession {
        try await TradersPostClient(token: "t", baseURL: URL(string: stub.url)!).streaming.open()
    }

    func testAStreamSessionAnswerIsReadUpToOneMiBAndNoMore() async throws {
        let headers = ["Content-Type": "application/json"]
        let fits = try OAuthStub(status: 200, body: session(padding: 100_000), headers: headers)
        defer { fits.stop() }

        let read = try await open(fits)
        XCTAssertEqual(read.subprotocol, "traderspost.v1")

        let huge = try OAuthStub(status: 200, body: session(padding: 2 << 20), headers: headers)
        defer { huge.stop() }

        do {
            _ = try await open(huge)
            XCTFail("an answer over 1 MiB was read")
        } catch let error as TradersPostError {
            XCTAssertEqual(error.kind, .decoding, "\(error)")
            XCTAssertTrue(error.message.contains("larger than 1048576 bytes"), error.message)
        }
    }

    func testTheSessionRequestFollowsNoRedirectWithItsToken() async throws {
        let target = try OAuthStub(status: 200, body: "{}")
        defer { target.stop() }
        let redirecting = try OAuthStub(status: 307, headers: ["Location": target.url + "/elsewhere"])
        defer { redirecting.stop() }

        do {
            _ = try await open(redirecting)
            XCTFail("expected the 307")
        } catch let error as TradersPostError {
            XCTAssertEqual(error.status, 307)
        }

        XCTAssertEqual(target.count, 0, "the redirect was followed, with the token")
    }
}

/// The answers of these operations are secrets (a webhook address, stream tickets): no error of a 2xx keeps one.
final class SecretAnswerTests: XCTestCase {
    private func answer(_ path: String, _ status: Int, _ body: String, _ underlying: any Error) throws -> TradersPostError {
        let response = try XCTUnwrap(HTTPURLResponse(url: URL(string: "http://localhost" + path)!, statusCode: status, httpVersion: nil, headerFields: nil))

        return TradersPostError(ErrorResponse.error(status, Data(body.utf8), response, underlying), write: true, idempotencyKey: "k")
    }

    private func everythingSaid(_ error: TradersPostError) -> String {
        var dumped = ""
        dump(error, to: &dumped)

        return dumped + String(reflecting: error) + error.description + String(describing: error.underlying)
    }

    func testAnErrorOfASecretAnswerKeepsNeitherTheBodyNorAParserError() throws {
        let broken = DecodingError.dataCorrupted(.init(codingPath: [], debugDescription: "Invalid value SECRET-1"))
        let replay = #"{"dry_run":false,"result":{"applied":true,"replayed":true,"message":"SECRET-1"},"preview":null}"#

        for path in ["/v1/strategies/s/webhook", "/v1/strategies/s/rotate-webhook", "/v1/streaming/sessions", "/api/v1/streaming/sessions"] {
            for (body, underlying) in [(#"{"url":"SECRET-1"}"#, broken as any Error), (#"{"url":"SECRET-1"#, URLError(.networkConnectionLost)), (replay, broken)] {
                let error = try answer(path, 200, body, underlying)

                XCTAssertNil(error.rawBody, path)
                XCTAssertFalse(everythingSaid(error).contains("SECRET-1"), "\(path): \(everythingSaid(error))")

                if error.kind == .decoding {
                    XCTAssertNil(error.underlying, path)
                    XCTAssertTrue(error.message.contains("body is left out"), error.message)
                }
            }

            XCTAssertNotNil(try answer(path, 422, #"{"detail":"no"}"#, broken).rawBody, "a refusal holds no secret")
        }
    }

    func testAnotherAnswerKeepsItsBodyAndNoMessageRepeatsIt() throws {
        let broken = DecodingError.dataCorrupted(.init(codingPath: [], debugDescription: "Parsed JSON number <SECRET-1> does not fit"))
        let error = try answer("/v1/strategies/s", 200, #"{"name":"SECRET-1"}"#, broken)

        XCTAssertNotNil(error.rawBody)
        XCTAssertNotNil(error.underlying)
        XCTAssertFalse(error.description.contains("SECRET-1"), error.description)
    }

    func testAnOAuthAnswerIsNotQuoted() async throws {
        let stub = try OAuthStub(status: 200, body: #"{"access_token":"a","token_type":"SECRET-1","issuer":"SECRET-1"}"#)
        defer { stub.stop() }
        let oauth = try OAuth(OAuthConfig(baseURL: stub.url, clientID: "c"))

        for call in [{ _ = try await oauth.refresh(refreshToken: "r") }, { _ = try await oauth.discover() }] as [() async throws -> Void] {
            do {
                try await call()
                XCTFail("expected a bad response")
            } catch let error as OAuthError {
                var dumped = ""
                dump(error, to: &dumped)
                XCTAssertFalse((dumped + error.description).contains("SECRET-1"), dumped)
            }
        }
    }
}

/// What a session of the caller's own raises, whatever its type, before an answer.
private final class Raising: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var error: any Error = URLError(.unknown)

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() { client?.urlProtocol(self, didFailWithError: Raising.error) }
    override func stopLoading() {}
}

private struct Boom: Error {
    let note = "SECRET-1"
}

/// A write whose HTTP client fails before an answer may have been applied, whatever the client raised.
final class CallerClientTests: XCTestCase {
    private func session() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [Raising.self]

        return URLSession(configuration: configuration)
    }

    private let raised: [any Error] = [
        TradersPostError(kind: .configuration, message: "SECRET-1"),
        Boom(),
        NSError(domain: "Proxy", code: 7, userInfo: [NSLocalizedDescriptionKey: "SECRET-1"]),
    ]

    private func failure(_ call: (TradersPostClient) async throws -> Void) async throws -> (TradersPostError, String) {
        let client = try TradersPostClient(token: "t", baseURL: URL(string: "http://localhost")!, session: session())

        do {
            try await call(client)
            XCTFail("the call succeeded")
            throw URLError(.unknown)
        } catch let error as TradersPostError {
            var dumped = ""
            dump(error, to: &dumped)

            return (error, dumped + error.description)
        }
    }

    func testAWriteWhoseClientFailsIsAnUnknownOutcome() async throws {
        for thrown in raised {
            Raising.error = thrown
            let (error, said) = try await failure { _ = try await $0.strategies.enable(id: "s", idempotencyKey: "k-1") }

            XCTAssertEqual(error.kind, .connection, said)
            XCTAssertTrue(error.outcomeUnknown, said)
            XCTAssertFalse(error.retryable)
            XCTAssertEqual(error.idempotencyKey, "k-1")
            XCTAssertFalse(said.contains("SECRET-1"), said)
        }
    }

    func testAReadWhoseClientFailsDoesNotPrintWhatItRaised() async throws {
        for thrown in raised {
            Raising.error = thrown
            let (error, said) = try await failure { _ = try await $0.account.get() }

            XCTAssertFalse(error.outcomeUnknown)
            XCTAssertFalse(said.contains("SECRET-1"), said)
        }
    }

    func testAnOAuthCallWhoseClientFailsThrowsTheSDKsError() async throws {
        Raising.error = Boom()
        var config = OAuthConfig(clientID: "c")
        config.session = session()

        do {
            _ = try await OAuth(config).refresh(refreshToken: "r")
            XCTFail("expected a failure")
        } catch let error as TradersPostError {
            var dumped = ""
            dump(error, to: &dumped)
            XCTAssertEqual(error.kind, .connection)
            XCTAssertFalse(dumped.contains("SECRET-1"), dumped)
        }
    }
}

/// A rotation that answers no URL was still applied: it is never a success, and never an unknown outcome.
final class RotationWithoutURLTests: XCTestCase {
    private func rotate(_ result: String, headers: [String: String] = [:]) async throws -> TradersPostError? {
        let stub = try OAuthStub(status: 200, body: #"{"dry_run":false,"result":\#(result),"preview":null}"#, headers: headers.merging(["Content-Type": "application/json"]) { $1 })
        defer { stub.stop() }
        let client = try TradersPostClient(token: "t", baseURL: URL(string: stub.url)!)

        do {
            _ = try await client.strategies.rotateWebhook(id: "s", idempotencyKey: "k-1")

            return nil
        } catch let error as TradersPostError {
            return error
        }
    }

    func testAMissingNullOrEmptyURLSaysToReadItWhetherOrNotItWasAReplay() async throws {
        for result in [#"{"webhook_id":"w"}"#, #"{"webhook_id":"w","url":null}"#, #"{"webhook_id":"w","url":""}"#, "{}", "null"] {
            for (headers, replayed) in [([String: String](), false), (["Idempotent-Replayed": "true"], true)] {
                let thrown = try await rotate(result, headers: headers)
                let error = try XCTUnwrap(thrown, "\(result) was a success")

                XCTAssertEqual(error.code, "secret_not_replayed", "\(result): \(error)")
                XCTAssertFalse(error.outcomeUnknown, result)
                XCTAssertFalse(error.retryable)
                XCTAssertEqual(error.idempotencyKey, "k-1")
                XCTAssertEqual(error.status, 200)
                XCTAssertNil(error.rawBody)
                XCTAssertTrue(error.message.contains("getWebhook"), error.message)
                XCTAssertEqual(error.message.contains("already applied"), replayed, "\(result): \(error.message)")
            }
        }

        let said = try await rotate(#"{"applied":true,"replayed":true}"#)
        XCTAssertTrue(said?.message.contains("already applied") ?? false, "the body says it")
    }
}

/// Closing a stream cancels the session request it waits for.
final class SessionPoolCancellationTests: XCTestCase {
    private final class Opening: @unchecked Sendable {
        private let lock = NSLock()
        private var calls = 0
        private var cancelled = 0

        var counts: (calls: Int, cancelled: Int) {
            lock.lock()
            defer { lock.unlock() }

            return (calls, cancelled)
        }

        private func add(call: Int, cancel: Int) {
            lock.lock()
            defer { lock.unlock() }
            calls += call
            cancelled += cancel
        }

        /// Waits until cancelled, as a request on the wire does.
        func open() async throws -> StreamingSession {
            add(call: 1, cancel: 0)

            do {
                try await Task.sleep(nanoseconds: 3_600_000_000_000)
            } catch {
                add(call: 0, cancel: 1)
                throw error
            }

            throw URLError(.unknown)
        }
    }

    private struct Wall: StreamClock {
        var now: Date { Date() }
        func sleep(for seconds: TimeInterval) async throws {}
    }

    private func wait(_ condition: () -> Bool) async {
        let deadline = Date().addingTimeInterval(10)

        while !condition(), Date() < deadline { await Task.yield() }
    }

    func testCancellingTheWaiterCancelsTheRequest() async throws {
        let opening = Opening()
        let pool = StreamSessionPool(open: { try await opening.open() })
        let first = Task { try await pool.session(for: .market, clock: Wall()) }
        await wait { opening.counts.calls == 1 }
        let second = Task { try await pool.session(for: .trading, clock: Wall()) }
        for _ in 0..<100 { await Task.yield() }

        // The one waiting behind gives up first, and asks for nothing afterwards.
        second.cancel()
        first.cancel()
        await wait { opening.counts.cancelled == 1 }

        XCTAssertEqual(opening.counts.cancelled, 1, "the request in flight was not cancelled")
        // A request that was not cancelled never ends, and neither would its waiters.
        guard opening.counts.cancelled == 1 else { return }

        _ = await first.result
        _ = await second.result
        XCTAssertEqual(opening.counts.calls, 1)
    }
}

/// The token provider shares the deadline of the call.
final class TokenProviderDeadlineTests: XCTestCase {
    /// Never answers, and does not notice that it is cancelled.
    private static let hung: TokenProvider = {
        await Task.detached { try? await Task.sleep(nanoseconds: 3_600_000_000_000) }.value

        return "late"
    }

    private func client(_ provider: @escaping TokenProvider, timeout: TimeInterval) throws -> TradersPostClient {
        try TradersPostClient(tokenProvider: provider, baseURL: URL(string: "http://localhost:1")!, timeout: timeout)
    }

    /// What `work` threw, or nil. It fails the test rather than hang it when `work` does not end.
    private func thrown(_ work: @escaping @Sendable () async throws -> Void) async -> (any Error)? {
        let ended = expectation(description: "ended")
        let task = Task { () -> (any Error)? in
            defer { ended.fulfill() }

            do {
                try await work()

                return nil
            } catch {
                return error
            }
        }
        let result = await XCTWaiter().fulfillment(of: [ended], timeout: 10)
        XCTAssertEqual(result, .completed, "the call did not end")

        return result == .completed ? await task.value : nil
    }

    func testAHungProviderEndsTheCallAtItsDeadlineWithNothingSent() async throws {
        let client = try client(Self.hung, timeout: 0.3)
        let calls: [@Sendable () async throws -> Void] = [
            { _ = try await client.account.get() },
            { _ = try await client.strategies.enable(id: "s", idempotencyKey: "k-1") },
            { _ = try await client.streaming.open() },
        ]

        for call in calls {
            let error = await thrown(call) as? TradersPostError
            XCTAssertEqual(error?.kind, .timeout, "\(String(describing: error))")
            XCTAssertEqual(error?.retryable, true)
            XCTAssertEqual(error?.outcomeUnknown, false)
            XCTAssertTrue(error?.message.contains("nothing was sent") ?? false)
        }
    }

    func testCancellingACallThatWaitsForTheProviderIsThePlainCancellation() async throws {
        let asked = expectation(description: "asked")
        let client = try client({ asked.fulfill(); return try await Self.hung() }, timeout: 60)
        let call = Task { try await client.account.get() }
        await fulfillment(of: [asked], timeout: 10)
        call.cancel()

        let error = await thrown { _ = try await call.value }
        XCTAssertTrue(error is CancellationError, "\(String(describing: error))")
    }

    func testClosingAStreamDoesNotWaitForTheProvider() async throws {
        let asked = expectation(description: "asked")
        let client = try client({ asked.fulfill(); return try await Self.hung() }, timeout: 60)
        let stream = client.stream(.market, subscriptions: [.quotes(["AAPL"])])
        let reading = Task { for try await _ in stream {} }
        await fulfillment(of: [asked], timeout: 10)

        _ = await thrown { await stream.close(); _ = await reading.result }
    }
}

/// Answers the headers, then a byte of the body again and again: never silent, never done.
private final class Drips: URLProtocol, @unchecked Sendable {
    private let stopped = Latch()

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "application/json"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        drip()
    }

    private func drip() {
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.05) { [weak self] in
            guard let self, !self.stopped.isRaised else { return }

            self.client?.urlProtocol(self, didLoad: Data(" ".utf8))
            self.drip()
        }
    }

    override func stopLoading() { stopped.raise() }
}

final class CallDeadlineTests: XCTestCase {
    func testAnAnswerThatDripsEndsAtTheTimeoutOfTheCall() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [Drips.self]
        let client = try TradersPostClient(token: "t", baseURL: URL(string: "http://localhost")!, session: URLSession(configuration: configuration))
        let ended = expectation(description: "ended")
        let call = Task { () -> (any Error)? in
            defer { ended.fulfill() }

            do {
                _ = try await client.strategies.enable(id: "s", idempotencyKey: "k-1", options: RequestOptions(timeout: 1))

                return nil
            } catch {
                return error
            }
        }
        await fulfillment(of: [ended], timeout: 10)

        let error = await call.value as? TradersPostError
        XCTAssertEqual(error?.kind, .timeout, "\(String(describing: error))")
        XCTAssertEqual(error?.outcomeUnknown, true)
    }

    func testTheTicketIsNotInADump() {
        var dumped = ""
        dump(StreamConnectRequest(url: URL(string: "wss://stream.test/s")!, subprotocol: "p", ticket: "SECRET-1"), to: &dumped)
        XCTAssertFalse(dumped.contains("SECRET-1"), dumped)
    }

    func testAStreamKeepsItsClient() async throws {
        weak var released: TradersPostClient?
        var client: TradersPostClient? = try TradersPostClient(token: "t", baseURL: URL(string: "http://localhost:1")!)
        released = client
        let stream = client?.stream(.market, subscriptions: [.quotes(["AAPL"])])
        client = nil

        XCTAssertNotNil(released)
        await stream?.close()
    }
}

final class UUIDOverloadTests: XCTestCase {
    func testAWalkOfAnAccountsItemsTakesAUUIDAsItsListDoes() throws {
        let client = try TradersPostClient(token: "t")

        _ = client.orders.listAll(id: UUID())
        _ = client.positions.listAll(id: UUID())
    }
}

/// A provider that gives up on something of its own has failed: the call was not cancelled.
final class TokenProviderCancellationTests: XCTestCase {
    func testAProvidersOwnCancellationErrorIsAProviderError() async throws {
        let client = try TradersPostClient(tokenProvider: { throw CancellationError() }, baseURL: URL(string: "http://localhost:1")!)

        do {
            _ = try await client.strategies.enable(id: "s", idempotencyKey: "k-1")
            XCTFail("expected a failure")
        } catch let error as TradersPostError {
            XCTAssertEqual(error.kind, .configuration)
            XCTAssertFalse(error.outcomeUnknown)
            XCTAssertTrue(error.message.contains("nothing was sent"), error.message)
        }
    }
}

/// The headers of a 409 arrive and the body is cut.
private final class Cut: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let response = HTTPURLResponse(url: request.url!, statusCode: 409, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "application/problem+json", "Content-Length": "200"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(#"{"code":"idem"#.utf8))
        client?.urlProtocol(self, didFailWithError: URLError(.networkConnectionLost))
    }

    override func stopLoading() {}
}

final class CutAnswerTests: XCTestCase {
    func testAWriteWhoseAnswerIsCutIsOfUnknownOutcome() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [Cut.self]
        let client = try TradersPostClient(token: "t", baseURL: URL(string: "http://localhost")!, session: URLSession(configuration: configuration))

        do {
            _ = try await client.strategies.enable(id: "s", idempotencyKey: "k-1")
            XCTFail("expected a failure")
        } catch let error as TradersPostError {
            XCTAssertTrue(error.outcomeUnknown, "\(error)")
            XCTAssertFalse(error.retryable)
            XCTAssertEqual(error.idempotencyKey, "k-1")
            // Foundation on Linux hands over no headers with the failure, so there it is an answer that never came.
            #if !canImport(FoundationNetworking)
            XCTAssertTrue(error.message.contains("cut off"), error.message)
            #endif
        }
    }
}

final class BaseURLQueryTests: XCTestCase {
    func testABaseURLWithAQueryOrAFragmentIsRefused() {
        for address in ["https://api.test?x=1", "https://api.test#part", "https://api.test/?"] {
            XCTAssertThrowsError(try TradersPostClient(token: "t", baseURL: URL(string: address)!), address)
        }
    }
}

/// A double of a protocol, which the options of a call pass through.
private final class OptionsDouble: AccountResourceProtocol {
    func get(options: RequestOptions) async throws -> AccountDetails { throw Given(options: options) }

    struct Given: Error { let options: RequestOptions }
}

final class OptionalOptionsTests: XCTestCase {
    func testThroughTheProtocolOptionsMayBeLeftOutNilOrAValue() async throws {
        let resource: any AccountResourceProtocol = OptionsDouble()
        let none: RequestOptions? = nil
        let client = try TradersPostClient(token: "t", baseURL: URL(string: "http://localhost:1")!)
        // Compiles only while the options may be an optional where another argument is left out.
        let pages: () async throws -> Void = { _ = try await client.brokers.list(options: none) }
        _ = pages

        let some: RequestOptions? = RequestOptions(timeout: 5)
        let plain = RequestOptions(timeout: 5)
        let calls: [(() async throws -> Void, TimeInterval?)] = [
            ({ _ = try await resource.get() }, nil), ({ _ = try await resource.get(options: nil) }, nil), ({ _ = try await resource.get(options: none) }, nil),
            ({ _ = try await resource.get(options: some) }, 5), ({ _ = try await resource.get(options: plain) }, 5),
        ]

        for (call, timeout) in calls {
            do {
                try await call()
                XCTFail("the double answers nothing")
            } catch let given as OptionsDouble.Given {
                XCTAssertEqual(given.options.timeout, timeout)
            }
        }
    }
}

/// Fails as a refused connection does, before any answer.
private final class Refused: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() { client?.urlProtocol(self, didFailWithError: URLError(.cannotFindHost)) }
    override func stopLoading() {}
}

final class CallerSessionTests: XCTestCase {
    func testAWriteWithNoAnswerThroughTheCallersSessionIsOfUnknownOutcome() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [Refused.self]
        let client = try TradersPostClient(token: "t", baseURL: URL(string: "http://localhost")!, session: URLSession(configuration: configuration))

        do {
            _ = try await client.strategies.enable(id: "s", idempotencyKey: "k-1")
            XCTFail("expected a failure")
        } catch let error as TradersPostError {
            XCTAssertTrue(error.outcomeUnknown, "\(error)")
            XCTAssertFalse(error.retryable)
        }

        // A read changes nothing, so it may be made again.
        do {
            _ = try await client.account.get()
            XCTFail("expected a failure")
        } catch let error as TradersPostError {
            XCTAssertFalse(error.outcomeUnknown)
            XCTAssertTrue(error.retryable)
        }
    }
}
