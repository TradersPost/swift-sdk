import XCTest
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import NIOCore
import NIOPosix
import NIOHTTP1
import TradersPost

// MARK: A local HTTP server that answers like an OAuth endpoint and keeps what it was sent.

struct Seen: Sendable {
    let method: String
    let path: String
    let headers: [String: String]
    let body: String

    var form: [String: String] {
        var fields: [String: String] = [:]

        for pair in body.split(separator: "&") {
            let parts = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            let decode = { (text: Substring) in text.replacingOccurrences(of: "+", with: " ").removingPercentEncoding ?? "" }
            fields[decode(parts[0])] = parts.count > 1 ? decode(parts[1]) : ""
        }

        return fields
    }
}

struct Reply: Sendable {
    var status = 200
    var headers: [String: String] = [:]
    var body = ""
    /// Never answers: the connection stays open and silent.
    var stall = false
    /// Answers the head at once and then one byte every `drip` seconds, for `dripCount` bytes: a body that never finishes in time.
    var drip: Double?
    var dripCount = 0
}

final class StubHandler: ChannelInboundHandler, @unchecked Sendable {
    typealias InboundIn = HTTPServerRequestPart
    typealias OutboundOut = HTTPServerResponsePart

    private let stub: OAuthStub
    private var head: HTTPRequestHead?
    private var body = Data()

    init(_ stub: OAuthStub) {
        self.stub = stub
    }

    private static func drip(_ context: ChannelHandlerContext, interval: Double, left: Int) {
        let loop = context.eventLoop
        let box = NIOLoopBound(context, eventLoop: loop)

        loop.scheduleTask(in: .milliseconds(Int64(interval * 1000))) {
            let context = box.value

            guard left > 0, context.channel.isActive else {
                context.close(promise: nil)

                return
            }

            var buffer = context.channel.allocator.buffer(capacity: 1)
            buffer.writeString(" ")
            context.writeAndFlush(NIOAny(HTTPServerResponsePart.body(.byteBuffer(buffer))), promise: nil)
            drip(context, interval: interval, left: left - 1)
        }
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        switch unwrapInboundIn(data) {
        case .head(let request):
            head = request
            body = Data()
        case .body(var buffer):
            body.append(contentsOf: buffer.readBytes(length: buffer.readableBytes) ?? [])
        case .end:
            guard let head else { return }

            var headers: [String: String] = [:]
            for (name, value) in head.headers { headers[name.lowercased()] = value }

            let reply = stub.answer(Seen(method: head.method.rawValue, path: head.uri, headers: headers, body: String(decoding: body, as: UTF8.self)))

            if reply.stall { return }

            var out = HTTPHeaders()
            for (name, value) in reply.headers { out.add(name: name, value: value) }

            if let interval = reply.drip {
                out.add(name: "Transfer-Encoding", value: "chunked")
                context.writeAndFlush(wrapOutboundOut(.head(HTTPResponseHead(version: .http1_1, status: HTTPResponseStatus(statusCode: reply.status), headers: out))), promise: nil)
                Self.drip(context, interval: interval, left: reply.dripCount)

                return
            }

            out.add(name: "Content-Length", value: String(reply.body.utf8.count))
            out.add(name: "Connection", value: "close")
            context.write(wrapOutboundOut(.head(HTTPResponseHead(version: .http1_1, status: HTTPResponseStatus(statusCode: reply.status), headers: out))), promise: nil)
            var buffer = context.channel.allocator.buffer(capacity: reply.body.utf8.count)
            buffer.writeString(reply.body)
            context.write(wrapOutboundOut(.body(.byteBuffer(buffer))), promise: nil)
            // Closed once everything is written: closing at once drops what of a large answer is still waiting to go out.
            let loop = context.eventLoop
            let box = NIOLoopBound(context, eventLoop: loop)
            let written = loop.makePromise(of: Void.self)
            written.futureResult.whenComplete { _ in box.value.close(promise: nil) }
            context.writeAndFlush(wrapOutboundOut(.end(nil)), promise: written)
        }
    }
}

final class OAuthStub: @unchecked Sendable {
    private let lock = NSLock()
    private var seen: [Seen] = []
    private var reply = Reply()
    private let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
    private var channel: (any Channel)?

    var url: String { "http://127.0.0.1:\(channel?.localAddress?.port ?? 0)" }

    init(status: Int = 200, body: String = "", headers: [String: String] = [:]) throws {
        reply = Reply(status: status, headers: headers, body: body)
        channel = try ServerBootstrap(group: group)
            .childChannelInitializer { channel in
                channel.eventLoop.makeCompletedFuture {
                    try channel.pipeline.syncOperations.configureHTTPServerPipeline()
                    try channel.pipeline.syncOperations.addHandler(StubHandler(self))
                }
            }
            .bind(host: "127.0.0.1", port: 0)
            .wait()
    }

    func answer(_ request: Seen) -> Reply {
        lock.lock()
        defer { lock.unlock() }
        seen.append(request)

        return reply
    }

    func answers(status: Int, body: String, headers: [String: String] = [:]) {
        lock.lock()
        reply = Reply(status: status, headers: headers, body: body)
        lock.unlock()
    }

    func stalls() {
        lock.lock()
        reply = Reply(stall: true)
        lock.unlock()
    }

    func drips(every seconds: Double, bytes: Int) {
        lock.lock()
        reply = Reply(drip: seconds, dripCount: bytes)
        lock.unlock()
    }

    var last: Seen? {
        lock.lock()
        defer { lock.unlock() }

        return seen.last
    }

    var count: Int {
        lock.lock()
        defer { lock.unlock() }

        return seen.count
    }

    func stop() {
        try? channel?.close().wait()
        try? group.syncShutdownGracefully()
    }
}

private struct Vectors: Decodable {
    struct PKCE: Decodable { let verifier: String; let challenge: String }
    struct Case: Decodable {
        let name: String
        let url: String
        let code: String?
        let error: String?
        let description: String?
        let failure: String?
    }
    struct Callbacks: Decodable { let state: String; let issuer: String; let cases: [Case] }
    struct Basic: Decodable { let clientId: String; let clientSecret: String; let encoded: String; let authorization: String }

    let pkce: PKCE
    let scopes: [String]
    let defaultScopes: [String]
    let callbacks: Callbacks
    let basic: Basic

    static func load() throws -> Vectors {
        let url = try XCTUnwrap(Bundle.module.url(forResource: "oauth-vectors", withExtension: "json"))

        return try JSONDecoder().decode(Vectors.self, from: Data(contentsOf: url))
    }
}

private let goodToken = #"{"access_token":"a1","token_type":"Bearer","expires_in":3600,"refresh_token":"r2","scope":"read:account read:trading"}"#

private func oauthError(_ call: () async throws -> some Any) async -> OAuthError? {
    do {
        _ = try await call()
    } catch let error as OAuthError {
        return error
    } catch {
        XCTFail("expected an OAuthError, got \(error)")
    }

    return nil
}

private func tradersPostError<T>(_ call: () throws -> T) -> TradersPostError? {
    do {
        _ = try call()
    } catch let error as TradersPostError {
        return error
    } catch {}

    return nil
}

final class OAuthTests: XCTestCase {
    private func helpers(_ stub: OAuthStub, _ config: OAuthConfig) throws -> OAuth {
        var config = config
        config.baseURL = stub.url

        return try OAuth(config)
    }

    func testTheCodeChallengeIsTheOneOfTheRFC7636Example() throws {
        let vectors = try Vectors.load()
        XCTAssertEqual(OAuth.codeChallenge(vectors.pkce.verifier), vectors.pkce.challenge)
    }

    func testACodeVerifierIsRandomAndAllowedByTheStandard() {
        let first = OAuth.newCodeVerifier()
        let second = OAuth.newCodeVerifier()
        XCTAssertEqual(first.count, 43)
        XCTAssertNotEqual(first, second)
        XCTAssertNil(first.rangeOfCharacter(from: CharacterSet(charactersIn: "+/=")))
    }

    func testTheScopesAndTheDefaultsAreTheOnesOfTheAPI() throws {
        let vectors = try Vectors.load()
        let all: [Scope] = [.readAccount, .readTrading, .writeConfig, .writeTradingPaper, .writeTradingLive, .streamMarket, .streamTrading]
        XCTAssertEqual(all.map(\.rawValue), vectors.scopes)
        XCTAssertEqual(Scope.defaults.map(\.rawValue), vectors.defaultScopes)
    }

    func testAnAuthorizationRequestCarriesPKCEAndAState() throws {
        let oauth = try OAuth(OAuthConfig(clientID: "app-1"))
        let request = try oauth.newAuthorizationRequest(redirectURI: "https://app.example/cb", scopes: [.readAccount, .writeTradingLive], resource: "https://api.traderspost.io/")
        XCTAssertTrue(request.url.absoluteString.hasPrefix(OAuth.defaultAuthorizationURL + "?"))

        let items = URLComponents(url: request.url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        let query = Dictionary(uniqueKeysWithValues: items.map { ($0.name, $0.value ?? "") })
        let want = [
            "response_type": "code", "client_id": "app-1", "redirect_uri": "https://app.example/cb", "scope": "read:account write:trading:live",
            "state": request.state, "code_challenge": OAuth.codeChallenge(request.codeVerifier), "code_challenge_method": "S256", "resource": "https://api.traderspost.io/",
        ]
        XCTAssertEqual(query, want)
        XCTAssertGreaterThanOrEqual(request.state.count, 32)
        XCTAssertEqual(request.codeVerifier.count, 43)
    }

    func testAnAuthorizationRequestWithoutScopesLeavesThemOutSoTheServerAsksForTheReadOnes() throws {
        let oauth = try OAuth(OAuthConfig(clientID: "app-1"))
        let request = try oauth.newAuthorizationRequest(redirectURI: "https://app.example/cb", state: "mine")
        let items = URLComponents(url: request.url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        XCTAssertNil(items.first { $0.name == "scope" })
        XCTAssertEqual(items.first { $0.name == "state" }?.value, "mine")
    }

    func testAnAuthorizationRequestForAnotherServerNeedsItsSignInPage() throws {
        let oauth = try OAuth(OAuthConfig(baseURL: "http://127.0.0.1:9", clientID: "app-1"))
        XCTAssertEqual(tradersPostError { try oauth.newAuthorizationRequest(redirectURI: "https://app.example/cb") }?.kind, .invalidArgument)

        let config = OAuthConfig(baseURL: "http://127.0.0.1:9", clientID: "app-1").withMetadata(OAuthMetadata(authorizationEndpoint: "http://127.0.0.1:9/oauth/authorize"))
        let request = try OAuth(config).newAuthorizationRequest(redirectURI: "https://app.example/cb")
        XCTAssertTrue(request.url.absoluteString.hasPrefix("http://127.0.0.1:9/oauth/authorize?"))
    }

    func testTheRedirectIsReadAsTheVectorsSay() throws {
        let vectors = try Vectors.load()
        XCTAssertGreaterThanOrEqual(vectors.callbacks.cases.count, 13)

        for c in vectors.callbacks.cases {
            do {
                let code = try OAuth.parseCallback(c.url, state: vectors.callbacks.state, issuer: vectors.callbacks.issuer)
                XCTAssertNil(c.error, c.name)
                XCTAssertNil(c.failure, c.name)
                XCTAssertEqual(code, c.code, c.name)
            } catch let error as OAuthError {
                // Found on the redirect, never on the wire: no HTTP status.
                XCTAssertEqual(error.status, 0, c.name)

                if let expected = c.error {
                    XCTAssertEqual(error.code, expected, c.name)
                    XCTAssertEqual(error.description, c.description ?? "", c.name)
                } else {
                    let want = ["state": OAuthError.stateMismatch, "issuer": OAuthError.issuerMismatch, "code": OAuthError.missingCode][c.failure ?? ""]
                    XCTAssertNotNil(want, c.name)
                    XCTAssertEqual(error.code, want, c.name)
                }
            }
        }
    }

    func testARedirectThatIsNotAnAbsoluteAddressIsAnInvalidArgumentNotAStateMismatch() {
        for url in ["", "/cb?code=x&state=s&iss=https%3A%2F%2Fapi.example", "cb?code=x", "   ", "://"] {
            XCTAssertEqual(tradersPostError { try OAuth.parseCallback(url, state: "s", issuer: "https://api.example") }?.kind, .invalidArgument, "'\(url)'")
        }
    }

    func testACallbackNeedsTheStateAndTheIssuerToCompareWith() {
        XCTAssertEqual(tradersPostError { try OAuth.parseCallback("https://a.example/cb?code=x", state: "", issuer: "https://api.example") }?.kind, .invalidArgument)
        XCTAssertEqual(tradersPostError { try OAuth.parseCallback("https://a.example/cb?code=x&state=s", state: "s", issuer: "") }?.kind, .invalidArgument)
    }

    func testAPublicAppExchangesTheCodeWithItsClientIdAndTheVerifierAndNoSecret() async throws {
        let stub = try OAuthStub(body: goodToken)
        defer { stub.stop() }
        let oauth = try helpers(stub, OAuthConfig(clientID: "app-1"))
        let verifier = try Vectors.load().pkce.verifier
        let before = Date()
        let set = try await oauth.exchange(code: "c1", redirectURI: "https://app.example/cb", codeVerifier: verifier, resource: "https://api.traderspost.io/")
        let seen = try XCTUnwrap(stub.last)
        let want = ["grant_type": "authorization_code", "code": "c1", "redirect_uri": "https://app.example/cb", "code_verifier": verifier, "client_id": "app-1", "resource": "https://api.traderspost.io/"]
        XCTAssertEqual(seen.form, want)
        XCTAssertNil(seen.headers["authorization"])
        XCTAssertEqual(seen.path, "/oauth/token")
        XCTAssertEqual(seen.headers["content-type"], "application/x-www-form-urlencoded")
        XCTAssertEqual(seen.headers["user-agent"]?.hasPrefix("traderspost-swift/"), true)
        XCTAssertEqual(seen.headers["accept"], "application/json")
        XCTAssertEqual(set.accessToken, "a1")
        XCTAssertEqual(set.refreshToken, "r2")
        XCTAssertEqual(set.scopes, [.readAccount, .readTrading])
        XCTAssertGreaterThan(try XCTUnwrap(set.expiresAt), before.addingTimeInterval(59 * 60))
        XCTAssertFalse(set.isExpired())
        XCTAssertTrue(set.isExpired(margin: 7200))
    }

    func testAConfidentialAppSendsItsSecretInTheBodyOrAsBasicNeverBoth() async throws {
        let stub = try OAuthStub(body: goodToken)
        defer { stub.stop() }
        let verifier = try Vectors.load().pkce.verifier

        let post = try helpers(stub, OAuthConfig(clientID: "app 1", clientSecret: "s:3cret"))
        _ = try await post.exchange(code: "c", redirectURI: "https://a/cb", codeVerifier: verifier)
        var seen = try XCTUnwrap(stub.last)
        XCTAssertEqual(seen.form["client_secret"], "s:3cret")
        XCTAssertEqual(seen.form["client_id"], "app 1")
        XCTAssertNil(seen.headers["authorization"])

        let vector = try Vectors.load().basic
        let basic = try helpers(stub, OAuthConfig(clientID: vector.clientId, clientSecret: vector.clientSecret, clientAuth: .clientSecretBasic))
        _ = try await basic.exchange(code: "c", redirectURI: "https://a/cb", codeVerifier: verifier)
        seen = try XCTUnwrap(stub.last)
        let header = try XCTUnwrap(seen.headers["authorization"])
        XCTAssertEqual(header, vector.authorization)
        let raw = String(decoding: try XCTUnwrap(Data(base64Encoded: String(header.dropFirst(6)))), as: UTF8.self)
        XCTAssertEqual(raw, vector.encoded)
        XCTAssertNil(seen.form["client_secret"])
        XCTAssertNil(seen.form["client_id"])
    }

    func testASecretWithoutAMethodIsSentInTheBodyAsClientSecretPost() async throws {
        let stub = try OAuthStub(body: goodToken)
        defer { stub.stop() }
        let oauth = try helpers(stub, OAuthConfig(clientID: "app-1", clientSecret: "the-secret"))
        _ = try await oauth.refresh(refreshToken: "r1")
        let seen = try XCTUnwrap(stub.last)
        XCTAssertEqual(seen.form["client_secret"], "the-secret")
        XCTAssertEqual(seen.form["client_id"], "app-1")
        XCTAssertNil(seen.headers["authorization"])
    }

    func testARefreshKeepsTheOldRefreshTokenWhenTheAnswerHasNoNewOneAndCanAskForFewerScopes() async throws {
        let stub = try OAuthStub(body: #"{"access_token":"a9","token_type":"Bearer","expires_in":60,"scope":"read:account"}"#)
        defer { stub.stop() }
        let oauth = try helpers(stub, OAuthConfig(clientID: "app-1"))
        let set = try await oauth.refresh(refreshToken: "r1", scopes: [.readAccount])
        let form = try XCTUnwrap(stub.last).form
        XCTAssertEqual(form, ["grant_type": "refresh_token", "refresh_token": "r1", "scope": "read:account", "client_id": "app-1"])
        XCTAssertEqual(set.accessToken, "a9")
        XCTAssertEqual(set.refreshToken, "r1")
    }

    func testAnErrorOfTheTokenEndpointIsAnOAuthErrorWithTheStatusTheChallengeAndTheWait() async throws {
        let stub = try OAuthStub(status: 429, body: #"{"error":"temporarily_unavailable","error_description":"Too many requests."}"#, headers: ["Retry-After": "7", "WWW-Authenticate": #"Basic realm="oauth""#])
        defer { stub.stop() }
        let oauth = try helpers(stub, OAuthConfig(clientID: "app-1"))
        let refusal = await oauthError { try await oauth.refresh(refreshToken: "r1") }
        let error = try XCTUnwrap(refusal)
        XCTAssertEqual(error.code, "temporarily_unavailable")
        XCTAssertEqual(error.status, 429)
        XCTAssertEqual(error.retryAfter, 7)
        XCTAssertEqual(error.challenge, #"Basic realm="oauth""#)
        XCTAssertEqual(error.description, "Too many requests.")
        XCTAssertTrue(error.message.contains("temporarily_unavailable"))
        XCTAssertFalse(error.message.contains("r1"))
    }

    func testAnAnswerThatIsNotOAuthIsABadResponseAndNoRedirectIsFollowed() async throws {
        let target = try OAuthStub(body: goodToken)
        defer { target.stop() }
        let redirecting = try OAuthStub(status: 307, headers: ["Location": target.url + "/oauth/token"])
        defer { redirecting.stop() }

        // Its own session, and one the caller passes in (Foundation on Linux ignores the delegate of one task, so a session of the caller
        // there follows the redirect as it is configured to: it is theirs).
        var sessions: [URLSession?] = [nil]
        #if !canImport(FoundationNetworking)
        sessions.append(URLSession(configuration: .ephemeral))
        #endif

        for session in sessions {
            let oauth = try helpers(redirecting, OAuthConfig(clientID: "app-1", session: session))
            let refusal = await oauthError { try await oauth.refresh(refreshToken: "r1") }
            let error = try XCTUnwrap(refusal)
            XCTAssertEqual(error.code, OAuthError.badResponse)
            XCTAssertEqual(error.status, 307)
            XCTAssertEqual(target.count, 0, "the redirect was followed, with the secret")
        }
    }

    func testAConnectionFailureIsTheClientsErrorNotAnOAuthError() async throws {
        let oauth = try OAuth(OAuthConfig(baseURL: "http://127.0.0.1:1", clientID: "app-1"))

        do {
            _ = try await oauth.discover()
            XCTFail("expected an error")
        } catch let error as TradersPostError {
            XCTAssertEqual(error.kind, .connection)
        }
    }

    func testTheArgumentsOfAnExchangeAndARefreshAreCheckedBeforeAnythingIsSent() async throws {
        let oauth = try OAuth(OAuthConfig(baseURL: "http://127.0.0.1:1", clientID: "app-1"))
        let verifier = try Vectors.load().pkce.verifier
        let calls: [String: () async throws -> TokenSet] = [
            "no code": { try await oauth.exchange(code: "", redirectURI: "https://a/cb", codeVerifier: verifier) },
            "short verifier": { try await oauth.exchange(code: "c", redirectURI: "https://a/cb", codeVerifier: "short") },
            "no refresh": { try await oauth.refresh(refreshToken: "") },
        ]

        for (name, call) in calls {
            do {
                _ = try await call()
                XCTFail(name)
            } catch let error as TradersPostError {
                XCTAssertEqual(error.kind, .invalidArgument, name)
            }
        }
    }

    func testTheConfigurationIsCheckedWhenTheHelpersAreMade() {
        let bad = [
            "a base that is no address": OAuthConfig(baseURL: "api.example"),
            "http on another host": OAuthConfig(baseURL: "http://api.example"),
            "http on a lookalike of localhost": OAuthConfig(baseURL: "http://localhost.example.com"),
            "http on a subdomain of localhost": OAuthConfig(baseURL: "http://app.localhost"),
            "user information": OAuthConfig(baseURL: "https://user:pw@api.example"),
            "user information on loopback": OAuthConfig(baseURL: "http://u:p@127.0.0.1:8089"),
            "a backslash": OAuthConfig(baseURL: "http://evil.example\\@localhost"),
            "a space": OAuthConfig(baseURL: "https://api.example/ x"),
            "a control character": OAuthConfig(baseURL: "https://api.example/\u{0}"),
            "a newline": OAuthConfig(baseURL: "https://api.example\n"),
            "a delete character": OAuthConfig(baseURL: "https://api.example/\u{7f}"),
            "user information in an endpoint": OAuthConfig(clientID: "a", tokenEndpoint: "https://u:p@api.example/oauth/token"),
            "a backslash in an endpoint": OAuthConfig(clientID: "a", registrationEndpoint: "https://api.example\\@evil.example/register"),
            "a control character in an endpoint": OAuthConfig(clientID: "a", authorizationEndpoint: "https://api.example/a\tb"),
            "a timeout of zero": OAuthConfig(clientID: "a", timeout: 0),
            "a negative timeout": OAuthConfig(clientID: "a", timeout: -1),
            "a timeout that is not a number": OAuthConfig(clientID: "a", timeout: .nan),
            "an infinite timeout": OAuthConfig(clientID: "a", timeout: .infinity),
            "http with loopback as the user": OAuthConfig(baseURL: "http://127.0.0.1@api.example"),
            "ftp": OAuthConfig(baseURL: "ftp://api.example"),
            "http token endpoint": OAuthConfig(clientID: "a", tokenEndpoint: "http://api.example/oauth/token"),
            "http authorization endpoint": OAuthConfig(clientID: "a", authorizationEndpoint: "http://app.example/oauth/authorize"),
            "http registration endpoint": OAuthConfig(clientID: "a", registrationEndpoint: "http://api.example/oauth/register"),
            "http endpoint from the metadata": OAuthConfig(clientID: "a").withMetadata(OAuthMetadata(tokenEndpoint: "http://api.example/oauth/token")),
            "basic without a secret": OAuthConfig(clientID: "a", clientAuth: .clientSecretBasic),
            "post without a secret": OAuthConfig(clientID: "a", clientAuth: .clientSecretPost),
        ]

        for (name, config) in bad {
            XCTAssertEqual(tradersPostError { try OAuth(config) }?.kind, .configuration, name)
        }
    }

    func testDiscoveryAndRegistrationReadAndSendWhatTheStandardsSay() async throws {
        let stub = try OAuthStub()
        defer { stub.stop() }
        stub.answers(status: 200, body: #"{"issuer":"\#(stub.url)","authorization_endpoint":"https://app.example/oauth/authorize","token_endpoint":"https://api.example/oauth/token","registration_endpoint":"https://api.example/oauth/register","scopes_supported":["read:account"],"authorization_response_iss_parameter_supported":true,"client_id_metadata_document_supported":true}"#)
        let oauth = try helpers(stub, OAuthConfig())
        let meta = try await oauth.discover()
        XCTAssertEqual(stub.last?.path, "/.well-known/oauth-authorization-server")
        XCTAssertEqual(meta.issuer, stub.url)
        XCTAssertTrue(meta.authorizationResponseIssParameterSupported)
        XCTAssertTrue(meta.clientIDMetadataDocumentSupported)
        XCTAssertEqual(meta.scopesSupported, [.readAccount])
        XCTAssertNil(stub.last?.headers["authorization"])

        stub.answers(status: 201, body: #"{"client_id":"new-1","client_secret":"s3","client_secret_expires_at":0,"redirect_uris":["https://app.example/cb"],"token_endpoint_auth_method":"client_secret_post"}"#)
        let registered = try await oauth.register(name: "My app", redirectURIs: ["https://app.example/cb"], clientAuth: .clientSecretPost)
        XCTAssertEqual(registered.clientID, "new-1")
        XCTAssertEqual(registered.clientSecret, "s3")
        XCTAssertFalse(registered.description.contains("s3"))
        XCTAssertFalse(registered.debugDescription.contains("s3"))
        let seen = try XCTUnwrap(stub.last)
        XCTAssertEqual(seen.method, "POST")
        XCTAssertEqual(seen.path, "/oauth/register")
        XCTAssertEqual(seen.headers["content-type"], "application/json")
        let sent = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(seen.body.utf8)) as? [String: Any])
        XCTAssertEqual(sent["client_name"] as? String, "My app")
        XCTAssertEqual(sent["token_endpoint_auth_method"] as? String, "client_secret_post")
        XCTAssertEqual(sent["redirect_uris"] as? [String], ["https://app.example/cb"])
        XCTAssertEqual(Set(sent.keys), ["client_name", "redirect_uris", "token_endpoint_auth_method"])
        let before = stub.count

        do {
            _ = try await oauth.register(redirectURIs: [])
            XCTFail("expected an error")
        } catch let error as TradersPostError {
            XCTAssertEqual(error.kind, .invalidArgument)
        }

        do {
            _ = try await oauth.register(redirectURIs: ["https://app.example/cb"], clientAuth: .clientSecretBasic)
            XCTFail("expected an error")
        } catch let error as TradersPostError {
            XCTAssertEqual(error.kind, .invalidArgument)
        }

        XCTAssertEqual(stub.count, before, "a refused registration was sent")
    }

    func testTheProtectedResourceIsReadFromTheDefaultAddressOrTheOneAChallengeNames() async throws {
        let stub = try OAuthStub(body: #"{"resource":"https://api.example/","authorization_servers":["https://api.example"],"bearer_methods_supported":["header"]}"#)
        defer { stub.stop() }
        let oauth = try helpers(stub, OAuthConfig())
        let meta = try await oauth.protectedResource()
        XCTAssertEqual(meta.authorizationServers, ["https://api.example"])
        XCTAssertEqual(stub.last?.path, "/.well-known/oauth-protected-resource")

        let named = try XCTUnwrap(OAuth.resourceMetadataURL(wwwAuthenticate: #"Bearer realm="api", error="invalid_token", resource_metadata="\#(stub.url)/custom""#))
        XCTAssertEqual(named, stub.url + "/custom")
        _ = try await oauth.protectedResource(at: named)
        XCTAssertEqual(stub.last?.path, "/custom")
        XCTAssertNil(OAuth.resourceMetadataURL(wwwAuthenticate: #"Bearer realm="api""#))
    }

    func testAClientMetadataDocumentIsValidatedAndWrittenAsAPublicApp() throws {
        let document = ClientMetadataDocument(clientID: "https://app.example/oauth/client.json", clientName: "My app", redirectURIs: ["https://app.example/cb"])
        let decoded = try XCTUnwrap(JSONSerialization.jsonObject(with: document.json()) as? [String: Any])
        XCTAssertEqual(decoded["client_id"] as? String, document.clientID)
        XCTAssertEqual(decoded["token_endpoint_auth_method"] as? String, "none")
        XCTAssertEqual(decoded["client_name"] as? String, "My app")
        XCTAssertEqual(decoded["grant_types"] as? [String], ["authorization_code", "refresh_token"])
        XCTAssertEqual(decoded["response_types"] as? [String], ["code"])

        let bad = [
            "http": ClientMetadataDocument(clientID: "http://app.example/c.json", clientName: "x", redirectURIs: ["https://a/cb"]),
            "no path": ClientMetadataDocument(clientID: "https://app.example", clientName: "x", redirectURIs: ["https://a/cb"]),
            "no name": ClientMetadataDocument(clientID: "https://app.example/c.json", clientName: "", redirectURIs: ["https://a/cb"]),
            "no redirects": ClientMetadataDocument(clientID: "https://app.example/c.json", clientName: "x", redirectURIs: []),
        ]

        for (name, document) in bad {
            XCTAssertEqual(tradersPostError { try document.json() }?.kind, .invalidArgument, name)
        }
    }

    func testHttpIsAcceptedForTheMachineYouAreOnOnly() throws {
        for base in ["https://api.example", "http://localhost", "http://localhost:8080", "http://127.0.0.1:8089", "http://[::1]:8089", "http://LOCALHOST"] {
            XCTAssertNoThrow(try OAuth(OAuthConfig(baseURL: base)), base)
        }

        let endpoints = OAuthConfig(baseURL: "https://api.example").withMetadata(OAuthMetadata(authorizationEndpoint: "http://localhost:3000/authorize", tokenEndpoint: "http://[::1]:1/token", registrationEndpoint: "http://127.0.0.1/register"))
        XCTAssertNoThrow(try OAuth(endpoints))
    }

    func testTheSignInAddressMustBeHttpsToo() throws {
        let oauth = try OAuth(OAuthConfig(clientID: "app-1"))
        XCTAssertNotNil(try? oauth.newAuthorizationRequest(redirectURI: "https://a/cb"))
        XCTAssertEqual(tradersPostError { try OAuth(OAuthConfig(baseURL: "http://127.0.0.1:9", clientID: "app-1", authorizationEndpoint: "http://sso.example/authorize")) }?.kind, .configuration)
    }

    func testAnAuthorizationRequestNeedsAClientIdAndARedirectAddress() throws {
        let anonymous = try OAuth(OAuthConfig())
        XCTAssertEqual(tradersPostError { try anonymous.newAuthorizationRequest(redirectURI: "https://a/cb") }?.kind, .invalidArgument)
        let oauth = try OAuth(OAuthConfig(clientID: "app-1"))
        XCTAssertEqual(tradersPostError { try oauth.newAuthorizationRequest(redirectURI: "") }?.kind, .invalidArgument)
    }

    func testTheClientSecretIsNotInTheTextOfTheConfigurationOrTheHelpers() throws {
        let config = OAuthConfig(clientID: "app-1", clientSecret: "hunter2")
        let oauth = try OAuth(config)
        var dumped = ""
        dump(oauth, to: &dumped)
        dump(config, to: &dumped)

        for text in [String(describing: config), "\(config)", String(reflecting: config), "\(oauth)", String(reflecting: oauth)] {
            XCTAssertFalse(text.contains("hunter2"), text)
            XCTAssertTrue(text.contains("app-1"), text)
        }
        XCTAssertFalse(dumped.contains("hunter2"), dumped)
    }

    func testPrintingAnOAuthErrorShowsTheCodeTheDescriptionAndTheStatus() {
        let denied = OAuthError(code: "access_denied")
        XCTAssertEqual("\(denied)", "traderspost: oauth access_denied")

        let refused = OAuthError(code: "invalid_grant", description: "The code is not valid.", status: 400)
        XCTAssertEqual("\(refused)", "traderspost: oauth invalid_grant: The code is not valid. (HTTP 400)")
        XCTAssertEqual(String(describing: refused), refused.message)
        XCTAssertEqual(refused.description, "The code is not valid.")
    }

    func testTheTokensAreNotInTheTextOfATokenSet() {
        let set = TokenSet(accessToken: "secret-access", refreshToken: "secret-refresh", scopes: [.readAccount])
        var dumped = ""
        dump(set, to: &dumped)

        for text in [set.description, set.debugDescription, "\(set)", String(reflecting: set), dumped] {
            XCTAssertFalse(text.contains("secret"), text)
        }
        XCTAssertEqual(set.accessToken, "secret-access")
    }

    func testTheVerifierIsNotInTheTextOfAnAuthorizationRequest() throws {
        let request = try OAuth(OAuthConfig(clientID: "app-1")).newAuthorizationRequest(redirectURI: "https://a/cb")
        var dumped = ""
        dump(request, to: &dumped)

        for text in [request.description, request.debugDescription, "\(request)", String(reflecting: request), dumped] {
            XCTAssertFalse(text.contains(request.codeVerifier), text)
            XCTAssertTrue(text.contains("redacted") || dumped == text, text)
        }
        XCTAssertEqual(request.codeVerifier.count, 43)
    }

    func testTheSecretIsNotInTheTextOfARegisteredClient() throws {
        let client = try JSONDecoder().decode(RegisteredClient.self, from: Data(#"{"client_id":"new-1","client_secret":"hunter2-secret"}"#.utf8))
        XCTAssertEqual(client.clientSecret, "hunter2-secret")
        var dumped = ""
        dump(client, to: &dumped)

        for text in [client.description, client.debugDescription, "\(client)", String(reflecting: client), dumped] {
            XCTAssertFalse(text.contains("hunter2"), text)
            XCTAssertTrue(text.contains("new-1"), text)
        }
    }

    func testAStoredTokenSetAndRequestCanBeRebuiltAndAnswerExpired() throws {
        let past = TokenSet(accessToken: "a", refreshToken: "r", scopes: [.readAccount], expiresAt: Date().addingTimeInterval(-10))
        XCTAssertTrue(past.isExpired())
        let later = TokenSet(accessToken: "a", tokenType: "Bearer", refreshToken: "r", scopes: [], expiresAt: Date().addingTimeInterval(120))
        XCTAssertFalse(later.isExpired())
        XCTAssertFalse(later.isExpired(margin: 60))
        XCTAssertTrue(later.isExpired(margin: 300))
        XCTAssertFalse(TokenSet(accessToken: "a").isExpired(margin: 1e9))

        let url = try XCTUnwrap(URL(string: "https://app.example/authorize?state=s"))
        let request = AuthorizationRequest(url: url, state: "s", codeVerifier: try Vectors.load().pkce.verifier)
        XCTAssertEqual(request.state, "s")
        let client = RegisteredClient(clientID: "c", clientSecret: "x")
        XCTAssertEqual(client.clientID, "c")
    }

    func testTheCodeVerifierIsCheckedWithAnAnchorThatRefusesATrailingNewline() async throws {
        let oauth = try OAuth(OAuthConfig(baseURL: "http://127.0.0.1:1", clientID: "app-1"))
        let good = try Vectors.load().pkce.verifier

        for verifier in [good + "\n", good + " ", "\n" + good, String(repeating: "a", count: 129)] {
            do {
                _ = try await oauth.exchange(code: "c", redirectURI: "https://a/cb", codeVerifier: verifier)
                XCTFail("accepted \(verifier.debugDescription)")
            } catch let error as TradersPostError {
                XCTAssertEqual(error.kind, .invalidArgument, verifier.debugDescription)
            }
        }
    }

    func testAClientMetadataDocumentLeavesOutEmptyTextAndRefusesAFragmentAnywhere() throws {
        for empty in [nil, ""] {
            let document = ClientMetadataDocument(clientID: "https://app.example/c.json", clientName: "x", redirectURIs: ["https://a/cb"], clientURI: empty, logoURI: empty)
            let decoded = try XCTUnwrap(JSONSerialization.jsonObject(with: document.json()) as? [String: Any])
            XCTAssertNil(decoded["client_uri"])
            XCTAssertNil(decoded["logo_uri"])
        }

        let full = ClientMetadataDocument(clientID: "https://app.example/c.json", clientName: "x", redirectURIs: ["https://a/cb"], clientURI: "https://app.example", logoURI: "https://app.example/l.png")
        let decoded = try XCTUnwrap(JSONSerialization.jsonObject(with: full.json()) as? [String: Any])
        XCTAssertEqual(decoded["client_uri"] as? String, "https://app.example")
        XCTAssertEqual(decoded["logo_uri"] as? String, "https://app.example/l.png")

        for id in ["https://app.example/c.json#", "https://app.example/c.json#frag", "https://app.example/c#x/d.json"] {
            let document = ClientMetadataDocument(clientID: id, clientName: "x", redirectURIs: ["https://a/cb"])
            XCTAssertEqual(tradersPostError { try document.json() }?.kind, .invalidArgument, id)
        }
    }

    // MARK: Answers that are not the JSON of a standard

    func testAnAnswerThatIsNotAnOAuthAnswerIsABadResponse() async throws {
        let big = String(repeating: "a", count: (1 << 20) + 10)
        let cases: [(String, Int, String)] = [
            ("500 with an HTML page", 500, "<html><body>Internal error</body></html>"),
            ("200 with text", 200, "OK"),
            ("200 with an array", 200, "[]"),
            ("200 with no access_token", 200, #"{"token_type":"Bearer"}"#),
            ("200 with an empty access_token", 200, #"{"access_token":"","token_type":"Bearer"}"#),
            ("200 with a number as the access_token", 200, #"{"access_token":5}"#),
            ("a body over 1 MiB", 200, #"{"access_token":"\#(big)"}"#),
            ("an error body over 1 MiB", 400, #"{"error":"invalid_grant","error_description":"\#(big)"}"#),
            ("another token type", 200, #"{"access_token":"a","token_type":"mac"}"#),
        ]

        for (name, status, body) in cases {
            let stub = try OAuthStub(status: status, body: body)
            defer { stub.stop() }
            let oauth = try helpers(stub, OAuthConfig(clientID: "app-1"))
            let refusal = await oauthError { try await oauth.refresh(refreshToken: "r1") }
            let error = try XCTUnwrap(refusal, name)
            XCTAssertEqual(error.code, OAuthError.badResponse, name)
            XCTAssertEqual(error.status, status, name)
        }
    }

    func testASecondaryFieldOfTheWrongTypeNeverLosesTheTokens() async throws {
        let bodies = [
            #"{"access_token":"a1","token_type":null,"expires_in":"3600","scope":null,"refresh_token":null}"#,
            #"{"access_token":"a1","token_type":5,"expires_in":[1],"scope":{"a":1},"refresh_token":true}"#,
            #"{"access_token":"a1","expires_in":"soon","scope":7,"refresh_token":8}"#,
            #"{"access_token":"a1","token_type":"bearer","expires_in":3600.5}"#,
            #"{"access_token":"a1","token_type":""}"#,
        ]

        for body in bodies {
            let stub = try OAuthStub(body: body)
            defer { stub.stop() }
            let oauth = try helpers(stub, OAuthConfig(clientID: "app-1"))
            let set = try await oauth.refresh(refreshToken: "old")
            XCTAssertEqual(set.accessToken, "a1", body)
            XCTAssertEqual(set.refreshToken, "old", body)
            XCTAssertEqual(set.tokenType, body.contains("bearer") ? "bearer" : "Bearer", body)
        }

        let stub = try OAuthStub(body: bodies[0])
        defer { stub.stop() }
        let set = try await helpers(stub, OAuthConfig(clientID: "app-1")).refresh(refreshToken: "old")
        XCTAssertEqual(set.scopes, [])
        XCTAssertGreaterThan(try XCTUnwrap(set.expiresAt), Date().addingTimeInterval(59 * 60))
    }

    func testAHostileExpiresInIsClampedAndNeverCrashes() async throws {
        let ten = Date().addingTimeInterval(315_360_000 + 5)

        for value in ["1e30", "9223372036854775807", #""1e30""#, #""Infinity""#] {
            let stub = try OAuthStub(body: #"{"access_token":"a1","expires_in":\#(value)}"#)
            defer { stub.stop() }
            let set = try await helpers(stub, OAuthConfig(clientID: "app-1")).refresh(refreshToken: "r")
            let end = try XCTUnwrap(set.expiresAt, value)
            XCTAssertLessThan(end, ten, value)
            XCTAssertGreaterThan(end, Date().addingTimeInterval(315_360_000 - 60), value)
        }

        // A number of seconds that is zero or less means expired now, never "no expiry".
        for value in ["-5", "0", #""-1""#, #""0""#, #""-Infinity""#] {
            let stub = try OAuthStub(body: #"{"access_token":"a1","expires_in":\#(value)}"#)
            defer { stub.stop() }
            let set = try await helpers(stub, OAuthConfig(clientID: "app-1")).refresh(refreshToken: "r")
            let end = try XCTUnwrap(set.expiresAt, value)
            XCTAssertLessThanOrEqual(end, Date(), value)
            XCTAssertTrue(set.isExpired(), value)
        }

        // Absent, null or unreadable stays "no expiry".
        for value in [#""NaN""#, "null", "1e999", #""soon""#, "[1]"] {
            let stub = try OAuthStub(body: #"{"access_token":"a1","expires_in":\#(value)}"#)
            defer { stub.stop() }
            let set = try await helpers(stub, OAuthConfig(clientID: "app-1")).refresh(refreshToken: "r")
            XCTAssertNil(set.expiresAt, value)
            XCTAssertFalse(set.isExpired(), value)
        }
    }

    func testRetryAfterIsReadAsSecondsOrADateAndClamped() async throws {
        let date = { (seconds: TimeInterval) -> String in
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.timeZone = TimeZone(identifier: "GMT")
            formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss 'GMT'"

            return formatter.string(from: Date().addingTimeInterval(seconds))
        }
        let cases: [(String, String, (TimeInterval?) -> Bool)] = [
            ("seconds", "7", { $0 == 7 }),
            ("a date", date(60), { ($0 ?? 0) > 50 && ($0 ?? 0) <= 61 }),
            ("a date in the past", date(-600), { $0 == 0 }),
            ("huge", "1e30", { $0 == 315_360_000 }),
            ("the largest integer", "9223372036854775807", { $0 == 315_360_000 }),
            ("infinity", "inf", { $0 == 315_360_000 }),
            ("negative", "-5", { $0 == nil }),
            ("not a number", "NaN", { $0 == nil }),
            ("garbage", "soon", { $0 == nil }),
        ]

        for (name, header, check) in cases {
            let stub = try OAuthStub(status: 429, body: #"{"error":"temporarily_unavailable"}"#, headers: ["Retry-After": header])
            defer { stub.stop() }
            let refusal = await oauthError { try await helpers(stub, OAuthConfig(clientID: "app-1")).refresh(refreshToken: "r1") }
            let error = try XCTUnwrap(refusal, name)
            XCTAssertEqual(error.status, 429, name)
            XCTAssertTrue(check(error.retryAfter), "\(name): \(String(describing: error.retryAfter))")
        }
    }

    func testDiscoveryRefusesAServerThatNamesAnotherIssuer() async throws {
        let stub = try OAuthStub()
        defer { stub.stop() }
        let oauth = try helpers(stub, OAuthConfig())

        for (name, issuer) in [("another", #""https://evil.example""#), ("missing", "null"), ("empty", #""""#), ("a path added", "\"\(stub.url)/other\"")] {
            stub.answers(status: 200, body: #"{"issuer":\#(issuer),"token_endpoint":"https://api.example/oauth/token"}"#)
            let refusal = await oauthError { try await oauth.discover() }
            XCTAssertEqual(try XCTUnwrap(refusal, name).code, OAuthError.badResponse, name)
        }

        stub.answers(status: 200, body: #"{"token_endpoint":"https://api.example/oauth/token"}"#)
        let absent = await oauthError { try await oauth.discover() }
        XCTAssertEqual(absent?.code, OAuthError.badResponse)

        // The issuer is the address read from, exactly: a trailing slash on the issuer is another address, and the error says both.
        stub.answers(status: 200, body: #"{"issuer":"\#(stub.url)/"}"#)
        let slashedIssuer = await oauthError { try await oauth.discover() }
        XCTAssertEqual(slashedIssuer?.code, OAuthError.badResponse)
        XCTAssertTrue(slashedIssuer?.description.contains(stub.url + "/") ?? false)

        // A trailing slash of the base URL the caller gives is not part of the address the SDK reads from or compares with.
        stub.answers(status: 200, body: #"{"issuer":"\#(stub.url)"}"#)
        _ = try await oauth.discover()
        let slashed = try OAuth(OAuthConfig(baseURL: stub.url + "/"))
        _ = try await slashed.discover()
    }

    // MARK: Addresses, timeouts, margins, documents, decoders

    func testAnAddressErrorNeverPrintsTheUserInformationOfTheAddress() async throws {
        let oauth = try OAuth(OAuthConfig(baseURL: "http://127.0.0.1:1"))

        for address in ["https://alice:s3cret@api.example/meta", "http://alice:s3cret@127.0.0.1:9/meta", "https://api.example\\@evil.example/meta", "https://api.example/a b"] {
            do {
                _ = try await oauth.protectedResource(at: address)
                XCTFail("accepted \(address)")
            } catch let error as TradersPostError {
                XCTAssertEqual(error.kind, .invalidArgument, address)
                XCTAssertFalse(error.message.contains("s3cret"), error.message)
                XCTAssertFalse(error.message.contains("alice"), error.message)
            }
        }
    }

    func testATimeoutIsCappedAtAnHour() throws {
        XCTAssertNoThrow(try OAuth(OAuthConfig(timeout: 0.5)))
        XCTAssertNoThrow(try OAuth(OAuthConfig(timeout: 1e12)))
        XCTAssertEqual(OAuth.maxTimeout, 3600)
    }

    func testAHugeMarginNeverTrapsAndExpiresATokenThatHasAnExpiry() {
        let later = TokenSet(accessToken: "a", expiresAt: Date().addingTimeInterval(120))

        for margin in [TimeInterval.greatestFiniteMagnitude, .infinity, 1e300, TimeInterval(Int64.max)] {
            XCTAssertTrue(later.isExpired(margin: margin), "\(margin)")
            XCTAssertFalse(TokenSet(accessToken: "a").isExpired(margin: margin), "\(margin)")
        }

        XCTAssertFalse(later.isExpired(margin: -.infinity))
        XCTAssertFalse(later.isExpired(margin: .nan))
    }

    func testAStoredTokenSetRebuiltFromItsFourFieldsRefreshes() async throws {
        let stub = try OAuthStub(body: goodToken)
        defer { stub.stop() }
        let issued = try await helpers(stub, OAuthConfig(clientID: "app-1")).refresh(refreshToken: "r1")

        // What an app stores: the access token, the refresh token, when it ends and its scopes.
        let stored: [String: Any] = ["a": issued.accessToken, "r": issued.refreshToken, "e": issued.expiresAt?.timeIntervalSince1970 ?? 0, "s": issued.scopes.map(\.rawValue)]
        let data = try JSONSerialization.data(withJSONObject: stored)
        let back = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let rebuilt = TokenSet(
            accessToken: try XCTUnwrap(back["a"] as? String), refreshToken: try XCTUnwrap(back["r"] as? String),
            scopes: (back["s"] as? [String] ?? []).map { Scope(rawValue: $0) }, expiresAt: Date(timeIntervalSince1970: try XCTUnwrap(back["e"] as? Double))
        )

        XCTAssertEqual(rebuilt.accessToken, issued.accessToken)
        XCTAssertEqual(rebuilt.scopes, issued.scopes)
        XCTAssertEqual(try XCTUnwrap(rebuilt.expiresAt).timeIntervalSince1970, try XCTUnwrap(issued.expiresAt).timeIntervalSince1970, accuracy: 0.001)

        let renewed = try await helpers(stub, OAuthConfig(clientID: "app-1")).refresh(refreshToken: rebuilt.refreshToken)
        XCTAssertEqual(stub.last?.form["refresh_token"], "r2")
        XCTAssertEqual(renewed.accessToken, "a1")
    }

    func testAMetadataDocumentIsHeldToTheRulesOfTheServer() throws {
        let long = "https://app.example/" + String(repeating: "a", count: 90)
        XCTAssertEqual(long.utf8.count, 110)
        let atLimit = "https://app.example/" + String(repeating: "a", count: 80)
        XCTAssertEqual(atLimit.utf8.count, 100)
        XCTAssertNoThrow(try ClientMetadataDocument(clientID: atLimit, clientName: String(repeating: "n", count: 100), redirectURIs: ["https://a/cb"]).json())

        let ids = [
            "a query": "https://app.example/c.json?x=1", "an empty query": "https://app.example/c.json?", "user information": "https://user@app.example/c.json",
            "user information and a password": "https://u:p@app.example/c.json", "empty user information": "https://@app.example/c.json",
            "a fragment": "https://app.example/c.json#x", "a dot segment": "https://app.example/a/./c.json", "a dot dot segment": "https://app.example/a/../c.json",
            "an encoded dot segment": "https://app.example/a/%2e%2E/c.json", "a client id over 100 characters": long, "a space": "https://app.example/c j.json",
        ]

        for (name, id) in ids {
            let document = ClientMetadataDocument(clientID: id, clientName: "x", redirectURIs: ["https://a/cb"])
            XCTAssertEqual(tradersPostError { try document.json() }?.kind, .invalidArgument, name)
        }

        let name = ClientMetadataDocument(clientID: "https://app.example/c.json", clientName: String(repeating: "n", count: 101), redirectURIs: ["https://a/cb"])
        XCTAssertEqual(tradersPostError { try name.json() }?.kind, .invalidArgument)

        let redirects = [
            "http on another host": "http://app.example/cb", "http on a subdomain of localhost": "http://app.localhost/cb", "user information": "https://u:p@app.example/cb",
            "a fragment": "https://app.example/cb#x", "no scheme": "app.example/cb", "javascript": "javascript:alert(1)", "a scheme with no dot and no host": "myapp:/cb",
            "a browser scheme": "file:///etc/passwd", "a custom scheme with no path": "com.example.app:", "over 2048 characters": "https://app.example/" + String(repeating: "a", count: 2048),
            "a custom scheme with a fragment": "com.example.app:/cb#x", "a custom scheme with user information": "com.example.app://u@h/cb",
        ]

        for (name, redirect) in redirects {
            let document = ClientMetadataDocument(clientID: "https://app.example/c.json", clientName: "x", redirectURIs: [redirect])
            XCTAssertEqual(tradersPostError { try document.json() }?.kind, .invalidArgument, name)
        }

        for good in ["https://app.example/cb", "http://localhost:8080/cb", "http://127.0.0.1/cb", "http://[::1]:1/cb", "com.example.app:/oauth2redirect", "com.example.app:oauth2", "HTTP://LOCALHOST/cb"] {
            let document = ClientMetadataDocument(clientID: "https://app.example/c.json", clientName: "x", redirectURIs: [good])
            XCTAssertNoThrow(try document.json(), good)
        }
    }

    func testASecondaryFieldOfTheWrongTypeNeverLosesTheOneTimeClientSecret() async throws {
        let bodies = [
            #"{"client_id":"c1","client_secret":"shh","client_id_issued_at":1700000000.5,"client_secret_expires_at":0.5}"#,
            #"{"client_id":"c1","client_secret":"shh","client_id_issued_at":"soon","client_name":5,"redirect_uris":"x","grant_types":{"a":1},"response_types":[1],"token_endpoint_auth_method":[]}"#,
            #"{"client_id":"c1","client_secret":"shh","client_id_issued_at":1e30,"client_secret_expires_at":null}"#,
        ]

        for body in bodies {
            let stub = try OAuthStub(body: body)
            defer { stub.stop() }
            let registered = try await helpers(stub, OAuthConfig()).register(redirectURIs: ["https://app.example/cb"], clientAuth: .clientSecretPost)
            XCTAssertEqual(registered.clientID, "c1", body)
            XCTAssertEqual(registered.clientSecret, "shh", body)
        }

        // Only the client id is needed.
        for body in [#"{"client_secret":"shh"}"#, #"{"client_id":5}"#, #"{"client_id":""}"#] {
            let stub = try OAuthStub(body: body)
            defer { stub.stop() }
            let refusal = await oauthError { try await helpers(stub, OAuthConfig()).register(redirectURIs: ["https://app.example/cb"]) }
            XCTAssertEqual(refusal?.code, OAuthError.badResponse, body)
        }
    }

    func testTheMetadataDocumentsOfAServerAreReadLeniently() async throws {
        let stub = try OAuthStub()
        defer { stub.stop() }
        stub.answers(status: 200, body: #"{"issuer":"\#(stub.url)","token_endpoint":"https://api.example/t","scopes_supported":[1,2],"response_types_supported":"code","grant_types_supported":{"a":1},"authorization_response_iss_parameter_supported":"yes","client_id_metadata_document_supported":1,"registration_endpoint":7}"#)
        let metadata = try await helpers(stub, OAuthConfig()).discover()
        XCTAssertEqual(metadata.tokenEndpoint, "https://api.example/t")
        XCTAssertEqual(metadata.scopesSupported, [])
        XCTAssertEqual(metadata.registrationEndpoint, "")
        XCTAssertFalse(metadata.authorizationResponseIssParameterSupported)

        stub.answers(status: 200, body: #"{"resource":"https://api.example","authorization_servers":"x","scopes_supported":[true],"bearer_methods_supported":5}"#)
        let resource = try await helpers(stub, OAuthConfig()).protectedResource()
        XCTAssertEqual(resource.resource, "https://api.example")
        XCTAssertEqual(resource.authorizationServers, [])
    }

    func testABlankEndpointOfTheMetadataKeepsTheOneThatWasConfigured() {
        let config = OAuthConfig(clientID: "a", authorizationEndpoint: "https://sso.example/authorize", tokenEndpoint: "https://sso.example/token", registrationEndpoint: "https://sso.example/register")
        let merged = config.withMetadata(OAuthMetadata(tokenEndpoint: "https://other.example/token"))
        XCTAssertEqual(merged.authorizationEndpoint, "https://sso.example/authorize")
        XCTAssertEqual(merged.tokenEndpoint, "https://other.example/token")
        XCTAssertEqual(merged.registrationEndpoint, "https://sso.example/register")
        XCTAssertEqual(config.withMetadata(OAuthMetadata()).tokenEndpoint, "https://sso.example/token")
        XCTAssertNil(OAuthConfig(clientID: "a").withMetadata(OAuthMetadata()).tokenEndpoint)
    }

    // MARK: Time

    func testAServerThatNeverAnswersIsATimeoutNotAnOAuthError() async throws {
        let stub = try OAuthStub()
        defer { stub.stop() }
        stub.stalls()
        let oauth = try helpers(stub, OAuthConfig(clientID: "app-1", timeout: 0.3))
        let started = Date()

        do {
            _ = try await oauth.refresh(refreshToken: "r1")
            XCTFail("expected a timeout")
        } catch let error as TradersPostError {
            XCTAssertEqual(error.kind, .timeout)
        }

        XCTAssertLessThan(Date().timeIntervalSince(started), 10)
    }

    func testABodyThatDripsCannotOutlastTheTimeout() async throws {
        let stub = try OAuthStub()
        defer { stub.stop() }
        stub.drips(every: 0.2, bytes: 100)
        let oauth = try helpers(stub, OAuthConfig(clientID: "app-1", timeout: 0.3))
        let started = Date()

        do {
            _ = try await oauth.refresh(refreshToken: "r1")
            XCTFail("expected a timeout")
        } catch let error as TradersPostError {
            XCTAssertEqual(error.kind, .timeout)
        }

        XCTAssertLessThan(Date().timeIntervalSince(started), 8, "the call lasted as long as the drip")
    }
}

// MARK: Against the mock of contract/server.js

final class OAuthContractTests: XCTestCase {
    private struct Recorded: Decodable {
        let path: String
        let body: String
    }

    private func baseURL() throws -> String {
        guard let value = ProcessInfo.processInfo.environment["CONTRACT_BASE_URL"], !value.isEmpty else {
            throw XCTSkip("CONTRACT_BASE_URL is not set: start `node contract/server.js 8089` and set it to http://127.0.0.1:8089")
        }

        return value
    }

    private func helpers(_ config: OAuthConfig) throws -> OAuth {
        var config = config
        config.baseURL = try baseURL()

        return try OAuth(config)
    }

    private func mock(_ path: String) async throws -> Data {
        try await URLSession.shared.data(from: URL(string: try baseURL() + path)!).0
    }

    private func bodies(to path: String) async throws -> [String] {
        try JSONDecoder().decode([Recorded].self, from: try await mock("/__requests")).filter { $0.path == path }.map(\.body)
    }

    func testSigningInFromTheAuthorizationRequestToARefreshedToken() async throws {
        _ = try await mock("/__reset")
        let meta = try await helpers(OAuthConfig(clientID: "contract-public")).discover()
        XCTAssertTrue(meta.authorizationResponseIssParameterSupported)
        XCTAssertTrue(meta.tokenEndpoint.hasSuffix("/oauth/token"))

        let oauth = try helpers(OAuthConfig(clientID: "contract-public").withMetadata(meta))
        let request = try oauth.newAuthorizationRequest(redirectURI: "https://app.example/cb", scopes: Scope.defaults)
        XCTAssertTrue(request.url.absoluteString.hasPrefix(meta.authorizationEndpoint + "?"))

        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        let state = request.state.addingPercentEncoding(withAllowedCharacters: allowed) ?? ""
        let issuer = meta.issuer.addingPercentEncoding(withAllowedCharacters: allowed) ?? ""
        let code = try OAuth.parseCallback("https://app.example/cb?code=contract-code&state=\(state)&iss=\(issuer)", state: request.state, issuer: meta.issuer)
        let set = try await oauth.exchange(code: code, redirectURI: "https://app.example/cb", codeVerifier: request.codeVerifier)
        XCTAssertEqual(set.accessToken, "contract-access-1")
        XCTAssertEqual(set.refreshToken, "contract-refresh")
        XCTAssertFalse(set.isExpired())

        // The challenge of the authorization URL is the S256 of the verifier the SDK later sends to the token endpoint.
        let sent = try await bodies(to: "/oauth/token")[0]
        let verifier = sent.split(separator: "&").first { $0.hasPrefix("code_verifier=") }.map { String($0.dropFirst("code_verifier=".count)) } ?? ""
        let challenge = URLComponents(url: request.url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "code_challenge" }?.value
        XCTAssertFalse(verifier.isEmpty)
        XCTAssertEqual(challenge, OAuth.codeChallenge(verifier), "the verifier on the wire does not match the challenge of the authorization URL")
        XCTAssertEqual(verifier, request.codeVerifier)

        let renewed = try await oauth.refresh(refreshToken: set.refreshToken, scopes: [.readAccount])
        XCTAssertEqual(renewed.accessToken, "contract-access-2")
        XCTAssertEqual(renewed.refreshToken, "contract-refresh-2")
        XCTAssertEqual(renewed.scopes.count, 1)
    }

    func testAConfidentialAppProvesItselfAsPostOrBasicAndAWrongSecretIsRefused() async throws {
        for method in [ClientAuthMethod.clientSecretPost, .clientSecretBasic] {
            let right = try helpers(OAuthConfig(clientID: "contract-confidential", clientSecret: "contract-secret", clientAuth: method))
            _ = try await right.refresh(refreshToken: "contract-refresh")

            let wrong = try helpers(OAuthConfig(clientID: "contract-confidential", clientSecret: "wrong", clientAuth: method))

            do {
                _ = try await wrong.refresh(refreshToken: "contract-refresh")
                XCTFail("a wrong secret was accepted")
            } catch let error as OAuthError {
                XCTAssertEqual(error.code, "invalid_client")
                XCTAssertEqual(error.status, 401)
                XCTAssertEqual(error.challenge?.hasPrefix("Basic") ?? false, method == .clientSecretBasic, "\(method): challenge \(error.challenge ?? "")")
            }
        }
    }

    func testTheErrorsOfTheTokenEndpointAreOAuthErrors() async throws {
        let oauth = try helpers(OAuthConfig(clientID: "contract-public"))
        let verifier = OAuth.newCodeVerifier()
        let cases: [(String, String, () async throws -> TokenSet)] = [
            ("a used code", "invalid_grant", { try await oauth.exchange(code: "contract-used-code", redirectURI: "https://a/cb", codeVerifier: verifier) }),
            ("a revoked refresh token", "invalid_grant", { try await oauth.refresh(refreshToken: "contract-revoked") }),
            ("a scope the grant never had", "invalid_scope", { try await oauth.refresh(refreshToken: "contract-refresh", scopes: ["read:everything"]) }),
            ("another resource", "invalid_target", { try await oauth.refresh(refreshToken: "contract-refresh", resource: "https://other.example/") }),
        ]

        for (name, code, call) in cases {
            do {
                _ = try await call()
                XCTFail(name)
            } catch let error as OAuthError {
                XCTAssertEqual(error.code, code, name)
                XCTAssertEqual(error.status, 400, name)
            }
        }

        let limited = try helpers(OAuthConfig(clientID: "contract-limited"))

        do {
            _ = try await limited.refresh(refreshToken: "contract-refresh")
            XCTFail("expected a 429")
        } catch let error as OAuthError {
            XCTAssertEqual(error.code, "temporarily_unavailable")
            XCTAssertEqual(error.status, 429)
            XCTAssertEqual(error.retryAfter, 1)
        }
    }

    func testTheRefreshTokenRotatesAndAnOldOneRevokesTheChain() async throws {
        let oauth = try helpers(OAuthConfig(clientID: "contract-public"))
        let chain = "contract-rot-swift"

        let first = try await oauth.refresh(refreshToken: "\(chain).0")
        XCTAssertEqual(first.refreshToken, "\(chain).1")
        let second = try await oauth.refresh(refreshToken: first.refreshToken)
        XCTAssertEqual(second.refreshToken, "\(chain).2")

        for token in ["\(chain).0", "\(chain).2"] {
            do {
                _ = try await oauth.refresh(refreshToken: token)
                XCTFail("\(token) was accepted")
            } catch let error as OAuthError {
                XCTAssertEqual(error.code, "invalid_grant", token)
                XCTAssertEqual(error.status, 400, token)
            }
        }
    }

    func testRegisteringAnAppAndReadingTheProtectedResource() async throws {
        let oauth = try helpers(OAuthConfig())
        let publicApp = try await oauth.register(name: "My app", redirectURIs: ["https://app.example/cb"])
        XCTAssertEqual(publicApp.clientID, "contract-public")
        XCTAssertNil(publicApp.clientSecret)

        let confidential = try await oauth.register(redirectURIs: ["https://app.example/cb"], clientAuth: .clientSecretPost)
        XCTAssertEqual(confidential.clientSecret, "contract-secret")

        do {
            _ = try await oauth.register(redirectURIs: Array(repeating: "https://app.example/cb", count: 21))
            XCTFail("expected a refusal")
        } catch let error as OAuthError {
            XCTAssertEqual(error.code, "invalid_redirect_uri")
        }

        let resource = try await oauth.protectedResource()
        XCTAssertEqual(resource.authorizationServers.count, 1)
    }
}

// MARK: The shared behaviour tables of oauth-vectors.json: every SDK runs the same cases, so the nine cannot drift.

private typealias Json = [String: Any]

private func table(_ name: String) throws -> (comment: String, cases: [Json]) {
    let url = try XCTUnwrap(Bundle.module.url(forResource: "oauth-vectors", withExtension: "json"))
    let root = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? Json)
    let section = try XCTUnwrap(root[name] as? Json, name)

    return (try XCTUnwrap(section["comment"] as? String, name), try XCTUnwrap(section["cases"] as? [Json], name))
}

private func vectorRoot() throws -> Json {
    let url = try XCTUnwrap(Bundle.module.url(forResource: "oauth-vectors", withExtension: "json"))

    return try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? Json)
}

private func jsonText(_ value: Any) throws -> String {
    String(decoding: try JSONSerialization.data(withJSONObject: value, options: [.fragmentsAllowed, .sortedKeys]), as: UTF8.self)
}

/// Answers every request with `{}`, so an address the helpers accept can be told from one they refuse without a network.
private final class EmptyAnswer: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "application/json"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data("{}".utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

final class OAuthTableTests: XCTestCase {
    private let cap: TimeInterval = 315_360_000

    private func helpers(_ stub: OAuthStub) throws -> OAuth {
        try OAuth(OAuthConfig(baseURL: stub.url, clientID: "app-1"))
    }

    private func verifier() -> String { OAuth.newCodeVerifier() }

    private func assertNoSecret(_ text: String, _ name: String) {
        XCTAssertFalse(text.contains("pw"), "\(name): \(text)")
        XCTAssertFalse(text.contains("user:"), "\(name): \(text)")
    }

    func testCapSecondsIsTenYears() throws {
        XCTAssertEqual(try vectorRoot()["capSeconds"] as? Double, cap)
    }

    func testAddressesAreAcceptedOrRefusedAsTheTableSays() async throws {
        let (_, cases) = try table("addresses")
        XCTAssertEqual(cases.count, 17)

        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [EmptyAnswer.self]
        let session = URLSession(configuration: configuration)

        for c in cases {
            let name = c["name"] as! String, url = c["url"] as! String, ok = c["ok"] as! Bool

            // (a) the base URL, (b) each endpoint.
            let configs = [
                ("base URL", OAuthConfig(baseURL: url, clientID: "app-1")),
                ("authorization endpoint", OAuthConfig(clientID: "app-1", authorizationEndpoint: url)),
                ("token endpoint", OAuthConfig(clientID: "app-1", tokenEndpoint: url)),
                ("registration endpoint", OAuthConfig(clientID: "app-1", registrationEndpoint: url)),
            ]

            for (place, config) in configs {
                do {
                    _ = try OAuth(config)
                    XCTAssertTrue(ok, "\(name) as the \(place) was accepted")
                } catch let error as TradersPostError {
                    XCTAssertFalse(ok, "\(name) as the \(place) was refused: \(error)")
                    XCTAssertEqual(error.kind, .configuration, "\(name) as the \(place)")
                    assertNoSecret("\(error) \(error.message)", "\(name) as the \(place)")
                } catch {
                    XCTFail("\(name) as the \(place): \(error)")
                }
            }

            // (c) the argument of protectedResource(at:).
            let oauth = try OAuth(OAuthConfig(baseURL: "https://api.example.test", clientID: "app-1", session: session))

            do {
                _ = try await oauth.protectedResource(at: url)
                XCTAssertTrue(ok, "\(name) as a resource address was accepted")
            } catch let error as TradersPostError where error.kind == .invalidArgument {
                XCTAssertFalse(ok, "\(name) as a resource address was refused: \(error)")
                assertNoSecret("\(error) \(error.message)", "\(name) as a resource address")
            } catch {
                XCTFail("\(name) as a resource address: \(error)")
            }
        }
    }

    func testTheLifetimeOfATokenIsReadAsTheTableSays() async throws {
        let (_, cases) = try table("lifetimes")
        XCTAssertEqual(cases.count, 11)

        for c in cases {
            let name = c["name"] as! String
            var body: Json = ["access_token": "a1"]
            if c["absent"] as? Bool != true { body["expires_in"] = c["expiresIn"] ?? NSNull() }

            let stub = try OAuthStub(body: try jsonText(body))
            defer { stub.stop() }
            let set = try await helpers(stub).exchange(code: "c", redirectURI: "https://a.example/cb", codeVerifier: verifier())
            let expect = c["expect"]

            if let seconds = expect as? NSNumber, !(expect is String) {
                let end = try XCTUnwrap(set.expiresAt, name)
                XCTAssertEqual(end.timeIntervalSinceNow, seconds.doubleValue, accuracy: 2, name)
                XCTAssertFalse(set.isExpired(margin: 0), name)
                XCTAssertTrue(set.isExpired(margin: seconds.doubleValue + 10), name)
            } else if expect as? String == "now" {
                XCTAssertTrue(set.isExpired(), name)
                XCTAssertLessThanOrEqual(try XCTUnwrap(set.expiresAt, name).timeIntervalSinceNow, 1, name)
            } else if expect as? String == "none" {
                XCTAssertNil(set.expiresAt, name)
                XCTAssertFalse(set.isExpired(margin: 1e15), name)
            } else if expect as? String == "capped" {
                XCTAssertEqual(try XCTUnwrap(set.expiresAt, name).timeIntervalSinceNow, cap, accuracy: 2, name)
            } else {
                XCTFail("\(name): unknown expectation \(String(describing: expect))")
            }
        }
    }

    func testRetryAfterIsReadAsTheTableSaysByTheHelpersAndTheMainClient() async throws {
        let (_, cases) = try table("retryAfter")
        XCTAssertEqual(cases.count, 6)

        for c in cases {
            let name = c["name"] as! String, header = c["header"] as! String
            let stub = try OAuthStub(status: 429, body: #"{"error":"temporarily_unavailable"}"#, headers: ["Retry-After": header])
            defer { stub.stop() }

            let refusal = await oauthError { try await helpers(stub).refresh(refreshToken: "r1") }
            let main: TradersPostError?

            do {
                _ = try await TradersPostClient(token: "t", baseURL: URL(string: stub.url)!).strategies.get(id: UUID())
                main = nil
            } catch {
                main = error as? TradersPostError
            }

            let oauth = try XCTUnwrap(refusal, name)
            XCTAssertEqual(oauth.status, 429, name)
            XCTAssertEqual(try XCTUnwrap(main, name).status, 429, name)

            for (who, found) in [("the helpers", oauth.retryAfter), ("the main client", main?.retryAfter)] {
                if let seconds = c["expect"] as? NSNumber, !(c["expect"] is String) {
                    XCTAssertEqual(found, seconds.doubleValue, "\(name) by \(who)")
                } else if c["expect"] as? String == "none" {
                    XCTAssertNil(found, "\(name) by \(who)")
                } else if c["expect"] as? String == "capped" {
                    XCTAssertEqual(found, cap, "\(name) by \(who)")
                } else {
                    XCTFail("\(name): unknown expectation")
                }
            }
        }
    }

    func testTheTokenAnswerIsReadAsTheTableSays() async throws {
        let (_, cases) = try table("tokens")
        XCTAssertEqual(cases.count, 9)

        for c in cases {
            let name = c["name"] as! String
            let stub = try OAuthStub(body: try jsonText(c["body"]!))
            defer { stub.stop() }
            let call = { try await self.helpers(stub).exchange(code: "c", redirectURI: "https://a.example/cb", codeVerifier: self.verifier()) }

            if let failure = c["failure"] as? String {
                let error = await oauthError(call)
                XCTAssertEqual(error?.code, failure, name)

                continue
            }

            let expect = c["expect"] as! Json
            let set = try await call()
            XCTAssertEqual(set.accessToken, expect["accessToken"] as? String, name)
            XCTAssertEqual(set.tokenType, expect["tokenType"] as? String, name)
            // Swift has no null text: no refresh token is the empty one.
            XCTAssertEqual(set.refreshToken, (expect["refreshToken"] as? String) ?? "", name)
            XCTAssertEqual(set.scopes.map(\.rawValue), expect["scopes"] as? [String], name)
            XCTAssertEqual(set.expiresAt != nil, expect["expires"] as? String == "set", name)
        }
    }

    func testTheRegistrationAnswerIsReadAsTheTableSays() async throws {
        let (_, cases) = try table("registrations")
        XCTAssertEqual(cases.count, 7)

        for c in cases {
            let name = c["name"] as! String
            let stub = try OAuthStub(status: 201, body: try jsonText(c["body"]!))
            defer { stub.stop() }
            let call = { try await self.helpers(stub).register(name: "App", redirectURIs: ["https://a.example/cb"]) }

            if let failure = c["failure"] as? String {
                let error = await oauthError(call)
                XCTAssertEqual(error?.code, failure, name)

                continue
            }

            let expect = c["expect"] as! Json
            let client = try await call()
            XCTAssertEqual(client.clientID, expect["clientId"] as? String, name)
            XCTAssertEqual(client.clientSecret, expect["clientSecret"] as? String, name)
        }
    }

    func testTheClientMetadataDocumentIsHeldToTheTable() throws {
        let (_, cases) = try table("clientMetadata")
        XCTAssertEqual(cases.count, 27)

        for c in cases {
            let name = c["name"] as! String
            let document = ClientMetadataDocument(clientID: c["clientId"] as! String, clientName: c["clientName"] as! String, redirectURIs: c["redirectUris"] as! [String])

            if c["ok"] as? Bool == true {
                XCTAssertNoThrow(try document.json(), name)
            } else {
                XCTAssertEqual(tradersPostError { try document.json() }?.kind, .invalidArgument, name)
            }
        }
    }

    /// What this SDK spells for each name of the manifest. A manifest edit forces an edit here, and each name is also referenced directly below,
    /// so a rename breaks the build.
    private static let spelled: [String: String] = [
        "operations.construct": "OAuth", "operations.withMetadata": "withMetadata", "operations.discover": "discover",
        "operations.protectedResource": "protectedResource", "operations.protectedResourceAt": "protectedResource",
        "operations.resourceMetadataUrl": "resourceMetadataURL", "operations.newCodeVerifier": "newCodeVerifier",
        "operations.codeChallenge": "codeChallenge", "operations.newAuthorizationRequest": "newAuthorizationRequest",
        "operations.parseCallback": "parseCallback", "operations.exchange": "exchange", "operations.refresh": "refresh",
        "operations.register": "register", "operations.clientMetadataDocumentJson": "json", "operations.defaultScopes": "defaults",
        "operations.tokenSet.expired": "isExpired",
        "types.oauth": "OAuth", "types.config": "OAuthConfig", "types.error": "OAuthError", "types.oauthMetadata": "OAuthMetadata",
        "types.protectedResourceMetadata": "ProtectedResourceMetadata", "types.registeredClient": "RegisteredClient",
        "types.clientMetadataDocument": "ClientMetadataDocument", "types.authorizationRequest": "AuthorizationRequest",
        "types.tokenSet": "TokenSet", "types.scope": "Scope", "types.clientAuthMethod": "ClientAuthMethod",
        "errorCodeNames.state_mismatch": "stateMismatch", "errorCodeNames.issuer_mismatch": "issuerMismatch",
        "errorCodeNames.missing_code": "missingCode", "errorCodeNames.bad_response": "badResponse",
        "errorFields.code": "code", "errorFields.description": "description", "errorFields.status": "status",
        "errorFields.retryAfter": "retryAfter", "errorFields.challenge": "challenge",
        "tokenSetFields.accessToken": "accessToken", "tokenSetFields.tokenType": "tokenType", "tokenSetFields.refreshToken": "refreshToken",
        "tokenSetFields.scopes": "scopes", "tokenSetFields.expiresAt": "expiresAt",
        "authorizationRequestFields.url": "url", "authorizationRequestFields.state": "state", "authorizationRequestFields.codeVerifier": "codeVerifier",
        "registeredClientFields.clientId": "clientID", "registeredClientFields.clientSecret": "clientSecret",
        "registeredClientFields.clientIdIssuedAt": "clientIDIssuedAt", "registeredClientFields.clientSecretExpiresAt": "clientSecretExpiresAt",
        "registeredClientFields.clientName": "clientName", "registeredClientFields.redirectUris": "redirectURIs",
        "registeredClientFields.grantTypes": "grantTypes", "registeredClientFields.responseTypes": "responseTypes",
        "registeredClientFields.tokenEndpointAuthMethod": "tokenEndpointAuthMethod",
        "scopes.read:account": "readAccount", "scopes.read:trading": "readTrading", "scopes.write:config": "writeConfig",
        "scopes.write:trading:paper": "writeTradingPaper", "scopes.write:trading:live": "writeTradingLive",
        "scopes.stream:market": "streamMarket", "scopes.stream:trading": "streamTrading", "scopes.defaults": "defaults",
    ]

    func testTheManifestNamesAreTheOnesThisSDKSpells() throws {
        let api = try XCTUnwrap(try vectorRoot()["api"] as? Json)
        var fromManifest: [String: String] = [:]

        for section in ["operations", "types", "errorCodeNames", "errorFields", "tokenSetFields", "authorizationRequestFields", "registeredClientFields", "scopes"] {
            for (key, value) in try XCTUnwrap(api[section] as? Json, section) {
                // Only the language-keyed entries; a null is "no equivalent in this language".
                guard let languages = value as? Json, let swift = languages["swift"] as? String else { continue }
                fromManifest["\(section).\(key)"] = swift
            }

            // A plain string entry is the name itself (the scope names map straight to a member).
            for (key, value) in try XCTUnwrap(api[section] as? Json, section) {
                if let swift = value as? String { fromManifest["\(section).\(key)"] = swift }
            }
        }

        XCTAssertEqual(fromManifest, Self.spelled)

        // The four codes are the error's own values.
        let codes = try XCTUnwrap(api["errorCodes"] as? [String])
        XCTAssertEqual(codes, [OAuthError.stateMismatch, OAuthError.issuerMismatch, OAuthError.missingCode, OAuthError.badResponse])
        XCTAssertEqual(codes.count, 4)

        // The scope members carry the wire strings, and the defaults are the manifest's list.
        let scopes = [Scope.readAccount, .readTrading, .writeConfig, .writeTradingPaper, .writeTradingLive, .streamMarket, .streamTrading]
        XCTAssertEqual(scopes.map(\.rawValue), try vectorRoot()["scopes"] as? [String])
        XCTAssertEqual(Scope.defaults.map(\.rawValue), try vectorRoot()["defaultScopes"] as? [String])
        XCTAssertEqual(OAuthError(code: "x").code, "x")
    }

    /// A reference to every public name of the manifest: a rename breaks the build.
    func testEveryManifestNameIsReferencedDirectly() throws {
        _ = OAuth.init as (OAuthConfig) throws -> OAuth
        _ = OAuthConfig.withMetadata as (OAuthConfig) -> (OAuthMetadata) -> OAuthConfig
        _ = OAuth.discover as (OAuth) -> () async throws -> OAuthMetadata
        _ = OAuth.protectedResource as (OAuth) -> () async throws -> ProtectedResourceMetadata
        _ = OAuth.protectedResource(at:) as (OAuth) -> (String) async throws -> ProtectedResourceMetadata
        _ = OAuth.resourceMetadataURL(wwwAuthenticate:) as (String) -> String?
        _ = OAuth.newCodeVerifier as () -> String
        _ = OAuth.codeChallenge as (String) -> String
        _ = OAuth.newAuthorizationRequest(redirectURI:scopes:state:resource:) as (OAuth) -> (String, [Scope], String?, String?) throws -> AuthorizationRequest
        _ = OAuth.parseCallback(_:state:issuer:) as (String, String, String) throws -> String
        _ = OAuth.exchange(code:redirectURI:codeVerifier:resource:) as (OAuth) -> (String, String, String, String?) async throws -> TokenSet
        _ = OAuth.refresh(refreshToken:scopes:resource:) as (OAuth) -> (String, [Scope], String?) async throws -> TokenSet
        _ = OAuth.register(name:redirectURIs:clientAuth:) as (OAuth) -> (String, [String], ClientAuthMethod) async throws -> RegisteredClient
        _ = ClientMetadataDocument.json as (ClientMetadataDocument) -> () throws -> Data
        _ = Scope.defaults as [Scope]
        _ = TokenSet.isExpired(margin:) as (TokenSet) -> (TimeInterval) -> Bool

        _ = [OAuth.self, OAuthConfig.self, OAuthError.self, OAuthMetadata.self, ProtectedResourceMetadata.self, RegisteredClient.self,
             ClientMetadataDocument.self, AuthorizationRequest.self, TokenSet.self, Scope.self, ClientAuthMethod.self] as [Any.Type]

        _ = (\OAuthError.code, \OAuthError.description, \OAuthError.status, \OAuthError.retryAfter, \OAuthError.challenge)
        _ = (\TokenSet.accessToken, \TokenSet.tokenType, \TokenSet.refreshToken, \TokenSet.scopes, \TokenSet.expiresAt)
        _ = (\AuthorizationRequest.url, \AuthorizationRequest.state, \AuthorizationRequest.codeVerifier)
        _ = (\RegisteredClient.clientID, \RegisteredClient.clientSecret, \RegisteredClient.clientIDIssuedAt, \RegisteredClient.clientSecretExpiresAt,
             \RegisteredClient.clientName, \RegisteredClient.redirectURIs, \RegisteredClient.grantTypes, \RegisteredClient.responseTypes,
             \RegisteredClient.tokenEndpointAuthMethod)
    }
}
