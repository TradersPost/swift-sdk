import XCTest
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import TradersPost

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
