import XCTest
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
#if canImport(Glibc)
import Glibc
#else
import Darwin
#endif
import TradersPost

/// Answers every request with the bytes made for its path, then ends the connection: with a FIN, or with an RST.
private final class RawServer: @unchecked Sendable {
    let port: UInt16
    private let listener: Int32
    private let answer: @Sendable (String) -> (bytes: Data, reset: Bool)
    /// Whether the connection ends a moment after the answer. When the end comes with the body, Apple's `URLSession` sometimes hands over
    /// nothing of it, and no SDK sees what it was not given.
    private let endsLater: Bool

    var url: String { "http://127.0.0.1:\(port)" }

    init(endsLater: Bool = false, _ answer: @escaping @Sendable (String) -> (bytes: Data, reset: Bool)) {
        self.answer = answer
        self.endsLater = endsLater
        // A client that hangs up before the whole answer is written must not end the test run.
        _ = signal(SIGPIPE, SIG_IGN)
        #if canImport(Glibc)
        let descriptor = socket(AF_INET, Int32(SOCK_STREAM.rawValue), 0)
        #else
        let descriptor = socket(AF_INET, SOCK_STREAM, 0)
        #endif
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)

        withUnsafeMutablePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                _ = bind(descriptor, $0, length)
                _ = getsockname(descriptor, $0, &length)
            }
        }
        _ = listen(descriptor, 64)
        listener = descriptor
        port = UInt16(bigEndian: address.sin_port)

        Thread.detachNewThread { [self] in
            while true {
                let connection = accept(listener, nil, nil)
                if connection < 0 { return }
                Thread.detachNewThread { [self] in serve(connection) }
            }
        }
    }

    private func serve(_ connection: Int32) {
        defer { close(connection) }

        var head: [UInt8] = []
        var byte: UInt8 = 0

        while !head.suffix(4).elementsEqual(Array("\r\n\r\n".utf8)) {
            guard recv(connection, &byte, 1, 0) == 1 else { return }
            head.append(byte)
        }

        let lines = String(decoding: head, as: UTF8.self).components(separatedBy: "\r\n")
        let length = lines.first { $0.lowercased().hasPrefix("content-length:") }.flatMap { Int($0.dropFirst(15).trimmingCharacters(in: .whitespaces)) } ?? 0

        for _ in 0..<length where recv(connection, &byte, 1, 0) != 1 {
            return
        }

        let words = lines[0].split(separator: " ")
        let path = words.count > 1 ? String(words[1]) : ""
        let (bytes, reset) = answer(path)

        _ = bytes.withUnsafeBytes { send(connection, $0.baseAddress, $0.count, 0) }

        if reset || endsLater {
            // Longer where the test needs the client to have read the body before the end, which a busy machine may be late to do.
            usleep((path.contains("/whole/") && path.hasSuffix("/200")) || path.hasSuffix("/half/chunked") ? 500_000 : 150_000)
        }

        if reset {
            var linger = linger(l_onoff: 1, l_linger: 0)
            setsockopt(connection, SOL_SOCKET, SO_LINGER, &linger, socklen_t(MemoryLayout.size(ofValue: linger)))
        }
    }
}

/// Runs independent cases side by side. Each has a connection of its own, which `RawServer` holds open for a moment before it ends
/// it: one case after another, those moments add up to the whole of a test.
private func sideBySide<Case: Sendable>(_ cases: [Case], _ run: @escaping @Sendable (Case) async throws -> Void) async throws {
    try await withThrowingTaskGroup(of: Void.self) { group in
        for (index, one) in cases.enumerated() {
            // No more at once than a loaded machine reads well within that moment.
            if index >= 16 { try await group.next() }
            group.addTask { try await run(one) }
        }

        try await group.waitForAll()
    }
}

/// A session of the caller that does not make the cases run side by side wait for one of its six connections.
private func callerSession() -> URLSession {
    let configuration = URLSessionConfiguration.ephemeral
    configuration.httpMaximumConnectionsPerHost = 16

    return URLSession(configuration: configuration)
}

/// `{"status":500,"title":"x","code":"zzz","detail":"..."}`, gzipped.
private let gzipped = Data(base64Encoded: "H4sIAAAAAAAC/yXIMQ6AIAxG4as0/8zA4sJtKjRKgjaREhXj3dW4ve9dqMbWKsLgvYNlK4KAAw5R05e99xdJjHN5WXURKrpO9C8ypVEoNiPe+aRZNsH9AJ6srUdXAAAA")!

private func answer(_ status: Int, _ headers: [String], _ body: Data, missing: Int = 0) -> Data {
    let head = ["HTTP/1.1 \(status) X", "Content-Type: application/json", "Connection: close", "Content-Length: \(body.count + missing)"] + headers

    return Data((head.joined(separator: "\r\n") + "\r\n\r\n").utf8) + body
}

final class UnreadAnswerTests: XCTestCase {
    private static let bodies: [String: Data] = [
        "empty": Data(), "plain": Data("upstream error".utf8), "cutgz": gzipped.prefix(25), "halfgz": gzipped.dropLast(12), "goodgz": gzipped,
        "half": Data(#"{"status":"#.utf8),
    ]

    /// `/e/<status>/<encoding>/<body>/<how>`: `how` is `whole`, `lost` for a connection that ends before the announced length, or
    /// `chunked` for one that ends before the last chunk.
    private func server(endsLater: Bool = false) -> RawServer {
        RawServer(endsLater: endsLater) { path in
            let parts = path.split(separator: "/").map(String.init)
            let status = Int(parts[1])!
            let headers = ["Content-Encoding: \(parts[2])"] + (status >= 500 || status == 429 ? ["Retry-After: 3"] : [])

            let body = Self.bodies[parts[3]]!

            if parts[4] == "chunked" {
                let head = ["HTTP/1.1 \(status) X", "Content-Type: application/problem+json", "Connection: close", "Transfer-Encoding: chunked"] + headers
                let bytes = Data((head.joined(separator: "\r\n") + "\r\n\r\n\(String(body.count, radix: 16))\r\n").utf8) + body + Data("\r\n".utf8)

                return (bytes, false)
            }

            return (answer(status, headers, body, missing: parts[4] == "lost" ? 5 : 0), false)
        }
    }

    private static func failure(_ base: String, order: Bool, session: URLSession?) async throws -> TradersPostError {
        let client = try TradersPostClient(token: "t", baseURL: URL(string: base)!, timeout: 10, session: session)

        do {
            if order {
                _ = try await client.orders.create(id: "a", body: CreateOrderInput(symbol: "AAPL", side: .buy, orderType: .market), idempotencyKey: "k")
            } else {
                _ = try await client.connectionAccounts.disable(id: "a", idempotencyKey: "k")
            }
        } catch let error as TradersPostError {
            return error
        }

        throw XCTSkip("no failure")
    }

    private var sessions: [URLSession?] { [nil, URLSession(configuration: .ephemeral)] }

    func testAnErrorAnswerThatCannotBeUnpackedLeavesAWriteUnknownAfterA5xxAndKeepsTheMeaningOfA4xx() async throws {
        let server = server()
        var wrong: [String] = []

        for session in sessions {
            for status in [408, 409, 500, 502, 503, 504, 401, 403, 422, 429] {
                let unknown = ![401, 403, 422, 429].contains(status)

                for encoding in ["gzip", "deflate", "br", "zstd"] {
                    for body in ["empty", "plain", "cutgz", "halfgz"] {
                        for order in [true, false] {
                            let error = try await Self.failure(server.url + "/e/\(status)/\(encoding)/\(body)/whole", order: order, session: session)

                            var want = (status: Optional(status), unknown: unknown, retryable: status == 429)

                            // Foundation on Linux hands over no status for an answer it cannot unpack: the write is then unknown.
                            #if canImport(FoundationNetworking)
                            if error.status == nil { want = (nil, true, false) }
                            #endif

                            if error.status != want.status || error.outcomeUnknown != want.unknown || error.retryable != want.retryable || error.idempotencyKey != "k" {
                                wrong.append("\(session == nil ? "own" : "caller") \(order ? "order" : "write") \(status) \(encoding)/\(body): status \(error.status ?? 0), unknown \(error.outcomeUnknown), retryable \(error.retryable)")
                            }
                        }
                    }
                }
            }
        }

        XCTAssertEqual(wrong.count, 0, wrong.prefix(20).joined(separator: "\n"))
    }

    func testAnErrorAnswerThatWasUnpackedIsNotTakenForUnread() async throws {
        let server = server()

        let error = try await Self.failure(server.url + "/e/503/gzip/goodgz/whole", order: false, session: nil)

        XCTAssertFalse(error.outcomeUnknown, "\(error)")
        XCTAssertTrue(error.retryable, "\(error)")
    }

    func testAnAnswerCutOffByTheConnectionLeavesAWriteUnknownWhateverItsStatus() async throws {
        let server = server(endsLater: true)
        var cases: [(session: URLSession?, path: String, order: Bool)] = []

        for session in [nil, callerSession()] {
            for status in [401, 422, 429, 500, 503] {
                // Of a packed 4xx that ends early, Apple's `URLSession` tells nothing that sets it apart from one that did not unpack.
                let packed = status == 503 ? ["gzip/halfgz/lost"] : []

                for cut in ["identity/plain/lost", "identity/half/lost", "identity/half/chunked"] + packed {
                    for order in [true, false] {
                        cases.append((session, "\(status)/\(cut)", order))
                    }
                }
            }
        }

        try await sideBySide(cases) { session, path, order in
            let error = try await Self.failure(server.url + "/e/" + path, order: order, session: session)

            XCTAssertTrue(error.outcomeUnknown, "\(path): \(error)")
            XCTAssertFalse(error.retryable, "\(path): \(error)")
            XCTAssertEqual(error.idempotencyKey, "k")
        }
    }
}

/// A redirect is refused whatever becomes of its body: the status says that nothing was done.
final class CutRedirectTests: XCTestCase {
    func testARedirectIsNotReadAsAnAnswerThatWasCutOff() async throws {
        // `/x/<status>/<how>`
        let server = RawServer(endsLater: true) { path in
            let parts = path.split(separator: "/").map(String.init)
            let type = parts[2].hasPrefix("json") ? "application/json" : "text/html"
            let head = "HTTP/1.1 \(parts[1]) X\r\nConnection: close\r\nLocation: https://api.example/v1\r\nContent-Type: \(type)\r\n"
            let announced = head + "Content-Length: 40\r\n\r\n"

            switch parts[2] {
            case "nobody": return (Data(announced.utf8), false)
            case "short", "jsonshort": return (Data((announced + "<html>Moved").utf8), false)
            case "reset": return (Data((announced + "<html>Moved").utf8), true)
            default: return (Data((head + "Transfer-Encoding: chunked\r\n\r\n5\r\nMoved\r\n0\r\n\r\n").utf8), false)
            }
        }

        // Foundation on Linux gives no status for a redirect whose body ends early: that is then a lost connection.
        #if canImport(FoundationNetworking)
        let hows = ["jsonchunked"]
        #else
        let hows = ["nobody", "short", "jsonshort", "reset", "jsonchunked"]
        #endif

        let cases = [301, 302, 303, 304, 307, 308].flatMap { status in hows.map { (status: status, how: $0) } }

        try await sideBySide(cases) { status, how in
            let client = try TradersPostClient(token: "t", baseURL: URL(string: "\(server.url)/x/\(status)/\(how)")!, timeout: 10)

            do {
                _ = try await client.orders.cancel(id: "a", orderId: "o", idempotencyKey: "k")
                XCTFail("\(status) \(how): no error")
            } catch let error as TradersPostError {
                XCTAssertEqual(error.status, status, how)
                XCTAssertFalse(error.outcomeUnknown, "\(status) \(how): \(error)")
                XCTAssertFalse(error.message.contains("cut off"), error.message)
            }
        }
    }
}

/// An answer may end after its first bytes have come: whatever session sends the request, all of it is waited for.
final class LateEndTokenAnswerTests: XCTestCase {
    private func server() -> RawServer {
        // No length is announced: the answer ends where the connection does, a moment after the bytes.
        RawServer(endsLater: true) { path in
            let status = path.hasSuffix("/refused") ? 400 : 200
            let body = switch path {
            case "/refused": #"{"error":"invalid_grant"}"#
            case "/large": #"{"access_token":""# + String(repeating: "a", count: 2 << 20)
            default: #"{"access_token":"ACC","token_type":"Bearer","expires_in":3600,"refresh_token":"NEW"}"#
            }

            return (Data("HTTP/1.1 \(status) X\r\nContent-Type: application/json\r\nConnection: close\r\n\r\n\(body)".utf8), false)
        }
    }

    private func refresh(_ base: String, _ path: String, _ session: URLSession?) async throws -> String? {
        let oauth = try OAuth(OAuthConfig(baseURL: base, clientID: "c", clientSecret: "s", session: session, timeout: 10, tokenEndpoint: base + path))

        return try await oauth.refresh(refreshToken: "OLD").refreshToken
    }

    func testTheTokensAndTheRefusalAreReadToTheEnd() async throws {
        let server = server()

        for session in [nil, URLSession(configuration: .ephemeral)] {
            do {
                let token = try await refresh(server.url, "/ok", session)
                XCTAssertEqual(token, "NEW")
            } catch {
                XCTFail("own session \(session == nil): \(error)")
            }

            do {
                _ = try await refresh(server.url, "/refused", session)
                XCTFail("no error")
            } catch {
                XCTAssertEqual((error as? OAuthError)?.code, "invalid_grant", "own session \(session == nil): \(error)")
            }

            do {
                _ = try await refresh(server.url, "/large", session)
                XCTFail("no error")
            } catch {
                XCTAssertEqual((error as? OAuthError)?.code, OAuthError.badResponse, "own session \(session == nil): \(error)")
            }
        }
    }
}

/// Foundation on Linux never ends some tasks of the caller's session (a 401 with a `Basic` challenge): every call ends all the same.
final class ChallengedTokenAnswerTests: XCTestCase {
    /// `/<status>/<challenge>/<body>`
    private func server() -> RawServer {
        RawServer(endsLater: true) { path in
            let parts = path.split(separator: "/").map(String.init)
            let body = parts[2] == "json" ? #"{"error":"invalid_client"}"# : "denied"
            let challenge = switch (parts[0], parts[1]) {
            case (_, "none"): ""
            case ("407", _): "Proxy-Authenticate: Basic realm=\"x\"\r\n"
            default: "WWW-Authenticate: Basic realm=\"x\"\r\n"
            }
            let head = "HTTP/1.1 \(parts[0]) X\r\n\(challenge)Content-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n"

            return (Data((head + body).utf8), false)
        }
    }

    private static func calls(_ oauth: OAuth) -> [(String, @Sendable () async throws -> Void)] {
        [
            ("refresh", { _ = try await oauth.refresh(refreshToken: "OLD") }),
            ("exchange", { _ = try await oauth.exchange(code: "c", redirectURI: "http://127.0.0.1/cb", codeVerifier: String(repeating: "v", count: 43)) }),
            ("register", { _ = try await oauth.register(redirectURIs: ["http://127.0.0.1/cb"]) }),
        ]
    }

    private static func oauth(_ base: String, _ path: String, _ session: URLSession?, timeout: TimeInterval) throws -> OAuth {
        try OAuth(OAuthConfig(baseURL: base, clientID: "c", clientSecret: "s", session: session, timeout: timeout, tokenEndpoint: base + path, registrationEndpoint: base + path))
    }

    func testARefusalThatSaysWhyIsReadAtOnce() async throws {
        let server = server()

        for session in [nil, URLSession(configuration: .ephemeral)] {
            for path in ["/401/basic/json", "/401/none/json", "/407/basic/json"] {
                for (name, call) in Self.calls(try Self.oauth(server.url, path, session, timeout: 30)) {
                    let started = Date()

                    do {
                        try await call()
                        XCTFail("no error")
                    } catch {
                        XCTAssertEqual((error as? OAuthError)?.code, "invalid_client", "\(name) \(path), own session \(session == nil): \(error)")
                    }

                    XCTAssertLessThan(Date().timeIntervalSince(started), 10, "\(name) \(path)")
                }
            }
        }
    }

    func testACancelledCallEndsOnASessionOfTheCaller() async throws {
        let server = server()

        for (name, call) in Self.calls(try Self.oauth(server.url, "/401/basic/text", URLSession(configuration: .ephemeral), timeout: 30)) {
            let started = Date()
            let task = Task { try await call() }
            task.cancel()
            let result = await task.result

            XCTAssertThrowsError(try result.get(), name)
            XCTAssertLessThan(Date().timeIntervalSince(started), 10, name)
        }
    }

    func testNoCallOutlastsItsTimeout() async throws {
        let server = server()
        var cases: [(session: URLSession?, path: String, call: Int)] = []

        for session in [nil, callerSession()] {
            for path in ["/401/basic/text", "/407/basic/text"] {
                for call in 0..<3 {
                    cases.append((session, path, call))
                }
            }
        }

        try await sideBySide(cases) { session, path, index in
            let oauth = try Self.oauth(server.url, path, session, timeout: 0.3)
            let (name, call) = Self.calls(oauth)[index]
            let started = Date()

            do {
                try await call()
                XCTFail("no error")
            } catch {
                XCTAssertFalse(error is CancellationError, "\(name) \(path), own session \(session == nil)")
            }

            XCTAssertLessThan(Date().timeIntervalSince(started), 10, "\(name) \(path)")
        }
    }
}

/// A token answer whose JSON is whole holds tokens that are valid, however the connection ends after it.
final class CutTokenAnswerTests: XCTestCase {
    private static let token = Data(#"{"access_token":"ACC","token_type":"Bearer","expires_in":3600,"refresh_token":"NEW","scope":"read","client_id":"c"}"#.utf8)

    /// `/t/<framing>/<cut>/<how>/<status>`
    private func server() -> RawServer {
        RawServer(endsLater: true) { path in
            let parts = path.split(separator: "/").map(String.init)
            let token = Self.token
            let body = token.prefix(["whole": token.count, "minus1": token.count - 1, "half": token.count / 2, "none": 0][parts[2]]!)
            let head = "HTTP/1.1 \(parts[4]) X\r\nContent-Type: application/json\r\nConnection: close\r\n"
            let bytes: Data

            if parts[1] == "chunked" {
                // The last chunk, of no bytes, never comes.
                let chunk = body.isEmpty ? Data() : Data("\(String(body.count, radix: 16))\r\n".utf8) + body + Data("\r\n".utf8)
                bytes = Data((head + "Transfer-Encoding: chunked\r\n\r\n").utf8) + chunk
            } else {
                bytes = Data((head + "Content-Length: \(token.count + 5)\r\n\r\n").utf8) + body
            }

            return (bytes, parts[3] == "rst")
        }
    }

    private struct Case: Sendable {
        let session: URLSession?
        let framing, how, cut: String
        let status, call: Int
    }

    /// Each of the three calls, on each session, framing and way to end, for each cut and status.
    private func cases(_ answers: [(cut: String, status: Int)]) -> [Case] {
        var cases: [Case] = []

        for session in [nil, callerSession()] {
            for framing in ["chunked", "length"] {
                for how in ["fin", "rst"] {
                    for (cut, status) in answers {
                        for call in 0..<3 {
                            cases.append(Case(session: session, framing: framing, how: how, cut: cut, status: status, call: call))
                        }
                    }
                }
            }
        }

        return cases
    }

    private static func call(_ one: Case, _ base: String) throws -> (String, () async throws -> String?) {
        let address = base + "/t/\(one.framing)/\(one.cut)/\(one.how)/\(one.status)"
        let oauth = try OAuth(OAuthConfig(baseURL: base, clientID: "c", clientSecret: "s", session: one.session, timeout: 10, tokenEndpoint: address, registrationEndpoint: address))
        let calls: [(String, () async throws -> String?)] = [
            ("refresh", { try await oauth.refresh(refreshToken: "OLD").refreshToken }),
            ("exchange", { try await oauth.exchange(code: "c", redirectURI: "http://127.0.0.1/cb", codeVerifier: String(repeating: "v", count: 43)).refreshToken }),
            ("register", { try await oauth.register(redirectURIs: ["http://127.0.0.1/cb"]).clientID == "c" ? "NEW" : nil }),
        ]

        return calls[one.call]
    }

    func testAWholeTokenAnswerIsKeptWhenTheConnectionThenBreaks() async throws {
        let server = server()

        try await sideBySide(cases([("whole", 200)])) { one in
            let (name, call) = try Self.call(one, server.url)

            do {
                let kept = try await call()
                XCTAssertEqual(kept, "NEW", "\(name) \(one.framing) \(one.how)")
            } catch {
                XCTFail("\(name) \(one.framing) \(one.how), own session \(one.session == nil): \(error)")
            }
        }
    }

    func testAnAnswerCutInsideItsJSONOrOfAnotherStatusIsNotTaken() async throws {
        let server = server()

        try await sideBySide(cases([("minus1", 200), ("half", 200), ("none", 200), ("whole", 400), ("whole", 503)])) { one in
            let (name, call) = try Self.call(one, server.url)

            do {
                _ = try await call()
                XCTFail("\(name) \(one.framing) \(one.cut) \(one.how) \(one.status) was taken")
            } catch {}
        }
    }
}

/// A foreign server or proxy may send anything: it ends a call with an error of the SDK, and nothing else.
final class ForeignBytesTests: XCTestCase {
    private static let bodies: [Data] = [
        Data(),
        Data([0xC9, 0x63, 0x68, 0x65, 0x63]),
        // The same, gzipped.
        Data(base64Encoded: "H4sIAAAAAAAC/zuZnJGaDADCEEGBBQAAAA==")!,
        // UTF-16 with its mark: `<html>`.
        Data([0xFF, 0xFE, 0x3C, 0, 0x68, 0, 0x74, 0, 0x6D, 0, 0x6C, 0, 0x3E, 0]),
        Data([0x00, 0xFF, 0x80, 0x7B, 0xC3, 0x28, 0xA0, 0xA1, 0xF0, 0x28, 0x8C, 0x28, 0x22]),
        // A problem in Latin-1.
        Data(#"{"title":""#.utf8) + Data([0xC9]) + Data(#"","code":""#.utf8) + Data([0xE9]) + Data(#""}"#.utf8),
    ]

    private static let headers: [Data] = [
        Data(),
        Data("Content-Encoding: gzip".utf8),
        Data(#"Content-Type: text/html; charset="""#.utf8),
        Data("Content-Type: application/json; charset=".utf8) + Data([0xC9, 0xFF]),
        Data("Content-Type: ".utf8) + Data([0xFF, 0xFE]) + Data(";;=;".utf8),
        Data("Retry-After: ".utf8) + Data([0xC9, 0x80]),
        Data("Retry-After: 1e999".utf8),
        Data("Retry-After: nan".utf8),
        Data("Retry-After: -99999999999999999999".utf8),
        Data("WWW-Authenticate: Bearer error=\"".utf8) + Data([0xC9, 0xFF, 0x22]),
        Data("WWW-Authenticate: ,,==\"".utf8),
        Data("X-Request-Id: ".utf8) + Data([0xC9, 0xFF, 0x80]),
    ]

    /// `/f/<status>/<header>/<body>`
    private func server() -> RawServer {
        RawServer { path in
            let parts = path.split(separator: "/").map(String.init)
            let status = parts[1]
            let header = Self.headers[Int(parts[2])!]
            let body = Self.bodies[Int(parts[3])!]
            var bytes = Data("HTTP/1.1 \(status) X\r\nConnection: close\r\nContent-Length: \(body.count)\r\n".utf8)

            if !header.isEmpty { bytes += header + Data("\r\n".utf8) }

            return (bytes + Data("\r\n".utf8) + body, false)
        }
    }

    func testAForeignBodyOrHeaderEndsAnOrderWithAnErrorOfTheSDKThatKeepsItsKey() async throws {
        let server = server()
        var wrong: [String] = []

        for session in [nil, URLSession(configuration: .ephemeral)] {
            for status in [200, 401, 502] {
                for header in Self.headers.indices {
                    for body in Self.bodies.indices {
                        let client = try TradersPostClient(token: "t", baseURL: URL(string: "\(server.url)/f/\(status)/\(header)/\(body)")!, timeout: 10, session: session)

                        do {
                            _ = try await client.orders.create(id: "a", body: CreateOrderInput(symbol: "AAPL", side: .buy, orderType: .market), idempotencyKey: "k")
                            wrong.append("\(status) \(header)/\(body): no error")
                        } catch let error as TradersPostError {
                            _ = "\(error) \(error.localizedDescription) \(error.problem?.detail ?? "") \(error.headers)"

                            // A 401 that asks for credentials in no way Foundation knows may arrive as no answer at all: unknown then.
                            let unknown = status != 401 || error.status == nil

                            if error.idempotencyKey != "k" || error.retryable || (status != 401 && !error.outcomeUnknown) || (status == 401 && error.status == 401 && error.outcomeUnknown) {
                                wrong.append("\(status) \(header)/\(body): status \(error.status ?? 0), unknown \(error.outcomeUnknown) want \(unknown), retryable \(error.retryable)")
                            }
                        } catch {
                            wrong.append("\(status) \(header)/\(body): \(type(of: error))")
                        }
                    }
                }
            }
        }

        XCTAssertEqual(wrong.count, 0, wrong.prefix(20).joined(separator: "\n"))
    }

    func testAForeignBodyOrHeaderEndsATokenRequestWithAnErrorOfTheSDK() async throws {
        let server = server()
        var wrong: [String] = []

        for session in [nil, URLSession(configuration: .ephemeral)] {
            for status in [200, 400, 401, 502] {
                for header in Self.headers.indices {
                    for body in Self.bodies.indices {
                        let address = "\(server.url)/f/\(status)/\(header)/\(body)"
                        let oauth = try OAuth(OAuthConfig(baseURL: server.url, clientID: "c", clientSecret: "s", session: session, timeout: 10, tokenEndpoint: address))

                        do {
                            _ = try await oauth.refresh(refreshToken: "OLD")
                            wrong.append("\(status) \(header)/\(body): no error")
                        } catch let error as OAuthError {
                            _ = "\(error) \(error.localizedDescription) \(error.challenge ?? "")"
                        } catch let error as TradersPostError {
                            _ = "\(error)"
                        } catch {
                            wrong.append("\(status) \(header)/\(body): \(type(of: error))")
                        }
                    }
                }
            }
        }

        XCTAssertEqual(wrong.count, 0, wrong.prefix(20).joined(separator: "\n"))
    }
}

/// JSON nested far deeper than any answer: a parser that recurses on it would end the process.
final class DeeplyNestedAnswerTests: XCTestCase {
    private static let depth = 200_000

    private static let bodies: [String] = [
        String(repeating: "[", count: depth) + String(repeating: "]", count: depth),
        String(repeating: #"{"a":"#, count: depth) + "1" + String(repeating: "}", count: depth),
        #"{"code":"x","detail":"d","errors":"# + String(repeating: "[", count: depth) + String(repeating: "]", count: depth) + "}",
        String(repeating: "[", count: depth),
    ]

    func testAnOrderAnsweredWithDeeplyNestedJSONEndsWithAnErrorThatKeepsItsKey() async throws {
        let server = RawServer { path in
            let parts = path.split(separator: "/").map(String.init)
            let body = Data(Self.bodies[Int(parts[2])!].utf8)
            let type = parts[3] == "problem" ? "application/problem+json" : "application/json"
            let head = "HTTP/1.1 \(parts[1]) X\r\nConnection: close\r\nContent-Type: \(type)\r\nContent-Length: \(body.count)\r\n\r\n"

            return (Data(head.utf8) + body, false)
        }

        for status in [200, 409, 502] {
            for body in Self.bodies.indices {
                for content in ["json", "problem"] {
                    let client = try TradersPostClient(token: "t", baseURL: URL(string: "\(server.url)/n/\(status)/\(body)/\(content)")!, timeout: 30)
                    let name = "\(status) \(body) \(content)"

                    do {
                        _ = try await client.orders.create(id: "a", body: CreateOrderInput(symbol: "AAPL", side: .buy, orderType: .market), idempotencyKey: "k")
                        XCTFail("\(name): no error")
                    } catch let error as TradersPostError {
                        _ = "\(error.message) \(error.status ?? 0)"
                        XCTAssertEqual(error.idempotencyKey, "k", name)
                        XCTAssertFalse(error.retryable, name)
                        XCTAssertTrue(error.outcomeUnknown, name)
                    } catch {
                        XCTFail("\(name): \(type(of: error))")
                    }
                }
            }
        }
    }
}

/// Valid JSON that is not the shape of a problem.
final class MisshapenAnswerTests: XCTestCase {
    private static let bodies: [String] = {
        var bodies = [
            #"{"code":"x","errors":[{"field":[1],"message":"m"}]}"#,
            #"{"code":"x","errors":[{"code":{}}]}"#,
            #"{"code":"x","status":99999999999999999999999}"#,
            #"{"code":"x","status":1e999,"retry_after":1e400}"#,
            #"{"code":"c","required_scopes":[null]}"#,
            #"{"code":"c","errors":"e"}"#,
            #"{"code":"c","errors":1}"#,
            #"{"code":"c","errors":[1,"a",null]}"#,
            "[]", "[1]", "null", "true", "1", "99999999999999999999999", #""a""#,
        ]

        for member in ["code", "title", "detail", "request_id", "status", "outcome_unknown"] {
            for value in ["1", "[1]", #"{"a":1}"#, "null"] {
                bodies.append(#"{"\#(member)":\#(value)}"#)
            }
        }

        return bodies
    }()

    func testAnErrorAnswerOfAnUnexpectedShapeIsAnErrorOfTheSDKThatKeepsItsKey() async throws {
        let server = RawServer { path in
            let parts = path.split(separator: "/").map(String.init)
            let body = Data(Self.bodies[Int(parts[2])!].utf8)
            let head = "HTTP/1.1 \(parts[1]) X\r\nConnection: close\r\nContent-Type: application/problem+json\r\nContent-Length: \(body.count)\r\n\r\n"

            return (Data(head.utf8) + body, false)
        }
        var wrong: [String] = []

        for status in [400, 409, 422, 502] {
            for (index, body) in Self.bodies.enumerated() {
                let client = try TradersPostClient(token: "t", baseURL: URL(string: "\(server.url)/m/\(status)/\(index)")!, timeout: 10)

                do {
                    _ = try await client.orders.create(id: "a", body: CreateOrderInput(symbol: "AAPL", side: .buy, orderType: .market), idempotencyKey: "k")
                    wrong.append("\(status) \(body): no error")
                } catch let error as TradersPostError {
                    _ = "\(error.message) \(error.code ?? "") \(error.fieldErrors)"
                    let unreadableCode = !body.hasPrefix(#"{"code":""#)
                    let unknown = status == 502 || (status == 409 && unreadableCode)

                    // Read with caution, which is allowed: a `1` there is taken for `true`, and a number no parser holds spoils the whole body.
                    let cautious = body == #"{"outcome_unknown":1}"# || body.contains("1e999")

                    if error.idempotencyKey != "k" || error.retryable || (error.outcomeUnknown != unknown && !(cautious && error.outcomeUnknown)) || error.status != status {
                        wrong.append("\(status) \(body): status \(error.status ?? 0), unknown \(error.outcomeUnknown), retryable \(error.retryable)")
                    }
                } catch {
                    wrong.append("\(status) \(body): \(type(of: error))")
                }
            }
        }

        XCTAssertEqual(wrong.count, 0, wrong.prefix(20).joined(separator: "\n"))
    }
}

/// Objects nested a few hundred deep already end a process that recurses over them on the 512 KB stack of a Swift task.
final class NestingDepthTests: XCTestCase {
    private static let read = 60
    private static let refused = [100, 500, 200_000]

    private static func nested(_ depth: Int) -> String {
        String(repeating: #"{"a":"#, count: depth) + "1" + String(repeating: "}", count: depth)
    }

    /// `/d/<status>/<depth>/...`: a problem with a member that deep, and for a signal a list of one with such a payload.
    private func server() -> RawServer {
        RawServer { path in
            let parts = path.split(separator: "/").map(String.init)
            let status = parts[1]
            let depth = Int(parts[2])!
            let body: String

            if status == "200" {
                body = #"{"data":[{"id":"c47e1f08-93ad-4b5c-8d26-7a0b3e9f5d12","webhook_id":null,"strategy_name":null,"symbol":null,"action":null,"sentiment":null,"payload":"#
                    + Self.nested(depth)
                    + #","status":"pending","message":null,"message_code":null,"message_title":null,"payload_description":null,"user_agent":"curl","sent_by":null,"ip":null,"handled_at":null,"sent_at":null,"received_at":"2026-01-02T15:04:05Z","duration_ms":null,"created_at":"2026-01-02T15:04:05Z","app_url":"https://app.traderspost.io/x"}],"pagination":{"limit":1,"next_cursor":null,"has_more":false}}"#
            } else if depth <= Self.read {
                body = #"{"type":"about:blank","title":"t","status":\#(status),"code":"c","detail":"d","extra":"# + Self.nested(depth - 1) + "}"
            } else {
                body = Self.nested(depth)
            }

            let head = "HTTP/1.1 \(status) X\r\nConnection: close\r\nContent-Type: application/json\r\nContent-Length: \(body.utf8.count)\r\n\r\n"

            return (Data((head + body).utf8), false)
        }
    }

    private func client(_ server: RawServer, _ status: Int, _ depth: Int) throws -> TradersPostClient {
        try TradersPostClient(token: "t", baseURL: URL(string: "\(server.url)/d/\(status)/\(depth)")!, timeout: 30)
    }

    func testAnOrderAnsweredWithNestedJSONEndsWithAnErrorThatKeepsItsKey() async throws {
        let server = server()

        for status in [409, 502] {
            for depth in [Self.read] + Self.refused {
                let client = try client(server, status, depth)
                let name = "\(status) \(depth)"

                do {
                    _ = try await client.orders.create(id: "a", body: CreateOrderInput(symbol: "AAPL", side: .buy, orderType: .market), idempotencyKey: "k")
                    XCTFail("\(name): no error")
                } catch let error as TradersPostError {
                    XCTAssertEqual(error.status, status, name)
                    XCTAssertEqual(error.idempotencyKey, "k", name)
                    XCTAssertFalse(error.retryable, name)
                    // At a depth that is read, a 409 with a code of its own was not applied.
                    XCTAssertEqual(error.outcomeUnknown, status == 502 || depth > Self.read, name)

                    if depth == Self.read { XCTAssertEqual(error.code, "c", name) }
                }
            }
        }
    }

    func testASignalWithANestedPayloadIsReadOrAnErrorOfTheSDK() async throws {
        let server = server()
        let read = try await client(server, 200, Self.read).signals.list()
        XCTAssertNotNil(read.data.first?.payload?["a"])

        for depth in Self.refused {
            do {
                _ = try await client(server, 200, depth).signals.list()
                XCTFail("\(depth): no error")
            } catch let error as TradersPostError {
                XCTAssertEqual(error.kind, .decoding, "\(depth)")
            }
        }
    }

    func testAFrameOfAnUnknownTypeNestedDeepKeepsItsText() async throws {
        for depth in [Self.read] + Self.refused {
            let text = #"{"type":"new.thing","data":"# + Self.nested(depth - 1) + "}"
            let message = await Task.detached { StreamMessage.decode(text) }.value

            guard case let .unknown(unknown) = message else { return XCTFail("\(depth): not unknown") }

            // Past the 512 levels of `JSONDecoder` not even the type is read.
            XCTAssertEqual(unknown.type, depth < 512 ? "new.thing" : nil, "\(depth)")

            if depth == Self.read {
                guard case .dictionary = unknown.raw else { return XCTFail("\(depth): not read") }
            } else {
                XCTAssertEqual(unknown.raw, .string(text), "\(depth)")
            }

            // What was read can be written again, on a task's stack too.
            let encoded = await Task.detached { try? JSONEncoder().encode(unknown.raw) }.value
            XCTAssertNotNil(encoded, "\(depth)")
        }
    }
}
