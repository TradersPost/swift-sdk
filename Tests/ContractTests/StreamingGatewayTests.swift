import XCTest
import Foundation
#if canImport(Glibc)
import Glibc
#endif
import NIOCore
import NIOPosix
import NIOHTTP1
import NIOSSL
import NIOWebSocket
import TradersPost

// The two real transports against a real socket: a WebSocket gateway inside the test process (SwiftNIO), whose scenario is chosen by the
// ticket in the Authorization header: ok | close4403 | close4410 | dropsMidMessage | tooLarge.

private let helloFrame = #"{"type":"hello","ts":"2026-01-02T15:04:06Z","protocol":"traderspost.stream.v1","session_id":"ses_1","expires_at":"2099-01-01T00:00:00Z","heartbeat_interval_ms":25000,"limits":{"max_subscriptions":25,"max_symbols":100,"max_message_bytes":16384},"accounts":[],"sources":[]}"#
private let quoteFrame = #"{"type":"quote","ts":"2026-01-02T15:04:07Z","subscriptions":["s1"],"source":{"connection_account_id":"5d1a7c93-0b8e-4a26-b7f4-6e3c9d02a148","mode":"paper","broker_slug":"alpaca","platform_broker_slug":"alpaca"},"data":{"symbol":"AAPL","asset_class":"us_equity","bid":"189.10","ask":"189.12","last":"189.11","mark":null,"quoted_at":"2026-01-02T15:04:07Z","status":"realtime","source":null}}"#

private final class GatewayHandler: ChannelInboundHandler, @unchecked Sendable {
    typealias InboundIn = WebSocketFrame
    typealias OutboundOut = WebSocketFrame

    private let scenario: String
    private var context: ChannelHandlerContext?

    init(scenario: String) {
        self.scenario = scenario
    }

    func handlerAdded(context: ChannelHandlerContext) {
        self.context = context
        // The upgrade may be complete already: speak first, like the gateway does.
        if context.channel.isActive { begin(context) }
    }

    func channelActive(context: ChannelHandlerContext) {
        begin(context)
    }

    private func begin(_ context: ChannelHandlerContext) {
        text(context, helloFrame)

        switch scenario {
        // Like the gateway, it closes a moment after the hello and not in the same TCP segment.
        case "close4403": later(context, 4403)
        case "close4410": later(context, 4410)
        case "dropsMidMessage":
            // The first fragment of a message, and then the connection is gone.
            var buffer = context.channel.allocator.buffer(capacity: 16)
            buffer.writeString(#"{"type":"quo"#)
            context.writeAndFlush(wrapOutboundOut(WebSocketFrame(fin: false, opcode: .text, data: buffer)), promise: nil)
            let channel = context.channel
            context.eventLoop.scheduleTask(in: .milliseconds(100)) { channel.close(promise: nil) }
        case "tooLarge": text(context, String(repeating: " ", count: 8 << 20))
        default: break
        }
    }

    private func later(_ context: ChannelHandlerContext, _ code: UInt16) {
        let loopBound = NIOLoopBound(context, eventLoop: context.eventLoop)
        context.eventLoop.scheduleTask(in: .milliseconds(100)) { [self] in close(loopBound.value, code) }
    }

    private func text(_ context: ChannelHandlerContext, _ string: String) {
        var buffer = context.channel.allocator.buffer(capacity: string.utf8.count)
        buffer.writeString(string)
        context.writeAndFlush(wrapOutboundOut(WebSocketFrame(fin: true, opcode: .text, data: buffer)), promise: nil)
    }

    private func close(_ context: ChannelHandlerContext, _ code: UInt16) {
        var buffer = context.channel.allocator.buffer(capacity: 2)
        buffer.writeInteger(code)
        let frame = WebSocketFrame(fin: true, opcode: .connectionClose, data: buffer)
        // The close is a handshake: the connection ends when the client answers (or after a second, if it never does).
        context.writeAndFlush(wrapOutboundOut(frame), promise: nil)
        let loop = context.eventLoop
        let channel = context.channel
        loop.scheduleTask(in: .seconds(1)) { channel.close(promise: nil) }
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        let frame = unwrapInboundIn(data)

        switch frame.opcode {
        case .text:
            var payload = frame.unmaskedData
            let message = payload.readString(length: payload.readableBytes) ?? ""
            guard message.contains("\"subscribe\"") else { return }
            let id = message.range(of: #""id":"([^"]*)""#, options: .regularExpression).map { String(message[$0]) } ?? #""id":"x""#
            text(context, #"{"type":"subscribed","ts":"2026-01-02T15:04:07Z",\#(id),"subscription_id":"s1","channels":["quotes"],"accounts":[],"sources":[],"rejected_symbols":[]}"#)
            text(context, quoteFrame)
            text(context, #"{"type":"brand_new_type","x":1}"#)
        case .ping:
            context.writeAndFlush(wrapOutboundOut(WebSocketFrame(fin: true, opcode: .pong, data: frame.unmaskedData)), promise: nil)
        case .connectionClose:
            context.close(promise: nil)
        default:
            break
        }
    }
}

private final class Gateway: @unchecked Sendable {
    let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
    let channel: any Channel

    let scheme: String

    init(tls: NIOSSLContext? = nil) throws {
        scheme = tls == nil ? "ws" : "wss"
        // One upgrader per channel: a shared one would be captured by the (Sendable) channel initializer.
        let makeUpgrader: @Sendable () -> NIOWebSocketServerUpgrader = { NIOWebSocketServerUpgrader(
            shouldUpgrade: { channel, head in
                // The gateway accepts the connection only with the subprotocol and a ticket.
                let protocols = head.headers[canonicalForm: "Sec-WebSocket-Protocol"].map { String($0) }
                guard protocols.contains("traderspost.v1"), head.headers.first(name: "Authorization") != nil else {
                    return channel.eventLoop.makeSucceededFuture(nil)
                }

                return channel.eventLoop.makeSucceededFuture(HTTPHeaders([("Sec-WebSocket-Protocol", "traderspost.v1")]))
            },
            upgradePipelineHandler: { channel, head in
                let ticket = head.headers.first(name: "Authorization")?.dropFirst("Bearer ".count) ?? ""
                let scenario = ticket.split(separator: "-").first.map(String.init) ?? "ok"

                return channel.pipeline.addHandler(GatewayHandler(scenario: scenario))
            }
        ) }

        channel = try ServerBootstrap(group: group)
            .serverChannelOption(ChannelOptions.socketOption(.so_reuseaddr), value: 1)
            .childChannelInitializer { channel in
                let config: NIOHTTPServerUpgradeConfiguration = (upgraders: [makeUpgrader()], completionHandler: { _ in })

                // The initializer runs on the channel's event loop, so the synchronous operations apply (and the upgraders need not be Sendable).
                do {
                    if let tls {
                        try channel.pipeline.syncOperations.addHandler(NIOSSLServerHandler(context: tls))
                    }

                    try channel.pipeline.syncOperations.configureHTTPServerPipeline(withServerUpgrade: config)
                } catch {
                    return channel.eventLoop.makeFailedFuture(error)
                }

                return channel.eventLoop.makeSucceededVoidFuture()
            }
            .bind(host: "127.0.0.1", port: 0)
            .wait()
    }

    var port: Int { channel.localAddress?.port ?? 0 }

    func shutdown() {
        try? channel.close().wait()
        try? group.syncShutdownGracefully()
    }

    func stream(_ scenario: String, host: String = "127.0.0.1", transport: any StreamTransport) throws -> TradersPostStream {
        let json = """
        {"subprotocol":"traderspost.v1","endpoints":{"market":{"url":"\(scheme)://\(host):\(port)/stream/market","ticket":"\(scenario)-\(UUID().uuidString.prefix(6))","expires_at":"2099-01-01T00:00:00Z"}},"accounts":[],"limits":{"max_connections":2,"max_subscriptions":25,"max_symbols":100,"max_message_bytes":16384}}
        """
        let session = try CodableHelper().jsonDecoder.decode(StreamingSession.self, from: Data(json.utf8))
        var options = StreamOptions()
        options.firstBackoff = 0.1
        // A close that should end the stream and does not must fail the test, not reconnect for ever.
        options.maxAttempts = 20

        return TradersPostStream(endpoint: .market, subscriptions: [.quotes(["AAPL"])], options: options, sessions: { session }, transport: transport, clock: SystemStreamClock())
    }
}

/// The checks every transport must pass, so the two cannot drift apart.
private func exercise(_ transport: @autoclosure () -> any StreamTransport) async throws {
    let gateway = try Gateway()
    defer { gateway.shutdown() }

    // Hello, subscribe, a typed quote and a message of a type this version does not know.
    let stream = try gateway.stream("ok", transport: transport())
    var seen = Set<String>()

    for try await event in stream {
        guard case let .message(message) = event else { continue }
        switch message {
        case let .quote(quote): XCTAssertEqual(quote.quote.last, "189.11"); seen.insert("quote")
        case let .unknown(unknown): if let type = unknown.type { seen.insert(type) }
        default: break
        }
        if seen.contains("brand_new_type") { break }
    }
    XCTAssertEqual(seen, ["quote", "brand_new_type"])
    await stream.close()

    // The close code of a revoked connection reaches the application intact.
    do {
        for try await _ in try gateway.stream("close4403", transport: transport()) {}
        XCTFail("expected the stream to fail")
    } catch let error as TradersPostStreamError {
        XCTAssertEqual(error.kind, .accessRemoved)
        XCTAssertEqual(error.closeCode, 4403)
    }

    // 4410 with a subscription, a connection that drops in the middle of a message and a message larger than the transport
    // takes all reconnect, and none surfaces an error or an unknown message.
    for scenario in ["close4410", "dropsMidMessage", "tooLarge"] {
        let stream = try gateway.stream(scenario, transport: transport())
        var reconnected = false

        for try await event in stream {
            if case let .message(.unknown(unknown)) = event, unknown.type != "brand_new_type" { XCTFail("\(scenario): part of a message was delivered") }
            if case .reconnecting = event { reconnected = true; break }
        }

        XCTAssertTrue(reconnected, scenario)
        await stream.close()
    }
}

#if os(Linux)
final class StreamingNIOGatewayTests: XCTestCase {
    func testTheNIOTransportAgainstARealSocket() async throws {
        try await exercise(NIOStreamTransport())
    }
}
#endif

#if os(Linux)
/// Takes the TCP connection (the kernel does, from the backlog) and never answers the upgrade.
private func silentGateway() throws -> (url: URL, stop: () -> Void) {
    let descriptor = socket(AF_INET, Int32(SOCK_STREAM.rawValue), 0)
    var address = sockaddr_in()
    address.sin_family = sa_family_t(AF_INET)
    address.sin_addr.s_addr = inet_addr("127.0.0.1")
    var length = socklen_t(MemoryLayout<sockaddr_in>.size)

    let ready = withUnsafeMutablePointer(to: &address) { pointer in
        pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            bind(descriptor, $0, length) == 0 && listen(descriptor, 8) == 0 && getsockname(descriptor, $0, &length) == 0
        }
    }
    guard ready else { throw URLError(.cannotConnectToHost) }

    return (URL(string: "ws://127.0.0.1:\(UInt16(bigEndian: address.sin_port))/stream/market")!, { _ = close(descriptor) })
}

final class StreamingNIOConnectTests: XCTestCase {
    func testAnUpgradeThatIsNeverAnsweredFailsTheConnect() async throws {
        let gateway = try silentGateway()
        defer { gateway.stop() }
        let request = StreamConnectRequest(url: gateway.url, subprotocol: "traderspost.v1", ticket: "t")

        do {
            _ = try await NIOStreamTransport(connectTimeout: 0.3).connect(request)
            XCTFail("nothing answered")
        } catch let failure as StreamHandshakeFailure {
            XCTAssertNil(failure.status, "no answer is retried")
            XCTAssertTrue(failure.message.contains("did not answer"), failure.message)
        }
    }

    func testACancelledConnectStopsWaiting() async throws {
        let gateway = try silentGateway()
        defer { gateway.stop() }
        let request = StreamConnectRequest(url: gateway.url, subprotocol: "traderspost.v1", ticket: "t")
        let connect = Task { _ = try await NIOStreamTransport(connectTimeout: 30).connect(request) }
        let started = Date()

        connect.cancel()

        do {
            try await connect.value
            XCTFail("nothing answered")
        } catch is CancellationError {}

        XCTAssertLessThan(Date().timeIntervalSince(started), 10)
    }
}
#endif

#if canImport(Darwin)
/// Holds its `101` until it is told to, and says when the connection has ended.
private final class SlowGateway: @unchecked Sendable {
    /// Answers a close frame by ending the connection, as a gateway does.
    private final class Closes: ChannelInboundHandler, Sendable {
        typealias InboundIn = WebSocketFrame

        func channelRead(context: ChannelHandlerContext, data: NIOAny) {
            guard unwrapInboundIn(data).opcode == .connectionClose else { return }

            context.close(promise: nil)
        }
    }

    let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
    let asked: EventLoopPromise<Void>
    let answer: EventLoopPromise<Void>
    /// Succeeds when the connection ends, with a close frame or without one: `URLSession` does not say that its frame goes out before the
    /// socket does.
    let closed: EventLoopPromise<Void>
    private var channel: (any Channel)?

    var url: URL { URL(string: "ws://127.0.0.1:\(channel?.localAddress?.port ?? 0)/s")! }

    init() throws {
        let (asked, answer, closed) = (group.next().makePromise(of: Void.self), group.next().makePromise(of: Void.self), group.next().makePromise(of: Void.self))
        (self.asked, self.answer, self.closed) = (asked, answer, closed)

        let makeUpgrader: @Sendable () -> NIOWebSocketServerUpgrader = { NIOWebSocketServerUpgrader(
            shouldUpgrade: { channel, _ in
                asked.succeed(())

                return answer.futureResult.hop(to: channel.eventLoop).map { HTTPHeaders() }
            },
            upgradePipelineHandler: { channel, _ in
                channel.eventLoop.makeCompletedFuture { try channel.pipeline.syncOperations.addHandler(Closes()) }
            }
        ) }

        channel = try ServerBootstrap(group: group)
            .childChannelInitializer { channel in
                channel.closeFuture.whenComplete { _ in closed.succeed(()) }

                let config: NIOHTTPServerUpgradeConfiguration = (upgraders: [makeUpgrader()], completionHandler: { _ in })

                return channel.eventLoop.makeCompletedFuture { try channel.pipeline.syncOperations.configureHTTPServerPipeline(withServerUpgrade: config) }
            }
            .bind(host: "127.0.0.1", port: 0)
            .wait()
    }

    func stop() {
        try? channel?.close().wait()
        try? group.syncShutdownGracefully()
    }
}

#if !canImport(FoundationNetworking)
final class AbandonedConnectTests: XCTestCase {
    /// A task cancelled while the `101` is on its way can leave its socket open for good, so it is closed once it has opened.
    func testAConnectNobodyWaitsForIsClosedWhenItOpens() async throws {
        let gateway = try SlowGateway()
        defer { gateway.stop() }
        let request = StreamConnectRequest(url: gateway.url, subprotocol: "traderspost.v1", ticket: "t")
        let connecting = Task { try await URLSessionStreamTransport().connect(request) }

        try await gateway.asked.futureResult.get()
        connecting.cancel()

        do {
            _ = try await connecting.value
            XCTFail("the connect was cancelled")
        } catch {
            XCTAssertTrue(error is CancellationError, "\(error)")
        }

        gateway.answer.succeed(())
        await ends(gateway)
    }

    /// The case that left sockets open: the cancel meets a `101` that is already on its way. Which of the two wins differs from one
    /// time to the next, so it is tried often.
    func testNoSocketStaysOpenWhenTheCancelMeetsThe101() async throws {
        for _ in 0..<100 {
            let gateway = try SlowGateway()
            defer { gateway.stop() }
            let request = StreamConnectRequest(url: gateway.url, subprotocol: "traderspost.v1", ticket: "t")
            let connecting = Task { try await URLSessionStreamTransport().connect(request) }

            try await gateway.asked.futureResult.get()
            gateway.answer.succeed(())
            connecting.cancel()

            // The connect may have won, and then the connection is the caller's to close.
            if let connection = try? await connecting.value { await connection.close(code: 1000, reason: "") }

            guard await ends(gateway) else { return }
        }
    }

    /// Whether the gateway saw the connection end, with a close frame or without one. The limit is under the 5 seconds after which the
    /// SDK cuts a handshake off by itself, so that the cut-off cannot pass for the close.
    @discardableResult
    private func ends(_ gateway: SlowGateway, file: StaticString = #filePath, line: UInt = #line) async -> Bool {
        let limit = gateway.group.next().scheduleTask(in: .seconds(3)) { gateway.closed.fail(ChannelError.connectTimeout(.seconds(3))) }
        defer { limit.cancel() }

        do {
            try await gateway.closed.futureResult.get()

            return true
        } catch {
            XCTFail("the socket was left open: \(error)", file: file, line: line)

            return false
        }
    }
}
#endif

final class StreamingURLSessionGatewayTests: XCTestCase {
    func testTheURLSessionTransportAgainstARealSocket() async throws {
        try await exercise(URLSessionStreamTransport())
    }
}
#endif


// A private CA: a throwaway authority made with the `openssl` of the machine, a server certificate it signed for 127.0.0.1, and a TLS
// gateway that uses it. The stream must refuse the server until the CA is trusted, and trust it once it is.
private struct ThrowawayCA: @unchecked Sendable {
    let ca: TrustedCertificates
    let context: NIOSSLContext

    /// - Parameters:
    ///   - names: The names the server's certificate is for.
    ///   - signedByAnother: Signed by a second authority, which is not the one in `ca`.
    init(names: String = "IP:127.0.0.1,DNS:localhost", signedByAnother: Bool = false) throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("tp-ca-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

        func run(_ arguments: [String]) throws {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
            process.arguments = ["openssl"] + arguments
            process.currentDirectoryURL = directory
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            try process.run()
            process.waitUntilExit()

            guard process.terminationStatus == 0 else { throw XCTSkip("openssl \(arguments.first ?? "") failed: no certificate to test with") }
        }

        try run(["req", "-x509", "-newkey", "rsa:2048", "-nodes", "-keyout", "ca.key", "-out", "ca.pem", "-days", "2", "-subj", "/CN=Throwaway test CA"])
        try run(["req", "-newkey", "rsa:2048", "-nodes", "-keyout", "server.key", "-out", "server.csr", "-subj", "/CN=127.0.0.1"])
        // What Apple asks of a server certificate of any authority: the names, and that it is for a server.
        try "subjectAltName=\(names)\nbasicConstraints=CA:FALSE\nextendedKeyUsage=serverAuth\n".write(to: directory.appendingPathComponent("ext.cnf"), atomically: true, encoding: .utf8)
        let signer = signedByAnother ? "other" : "ca"

        if signedByAnother {
            try run(["req", "-x509", "-newkey", "rsa:2048", "-nodes", "-keyout", "other.key", "-out", "other.pem", "-days", "2", "-subj", "/CN=Another test CA"])
        }

        try run(["x509", "-req", "-in", "server.csr", "-CA", "\(signer).pem", "-CAkey", "\(signer).key", "-CAcreateserial", "-out", "server.pem", "-days", "2", "-extfile", "ext.cnf"])

        // All of it is read into memory here: nothing on disk is needed once it is made.
        defer { try? FileManager.default.removeItem(at: directory) }
        ca = try TrustedCertificates(pem: String(contentsOf: directory.appendingPathComponent("ca.pem"), encoding: .utf8))
        let chain = try NIOSSLCertificate.fromPEMFile(directory.appendingPathComponent("server.pem").path)
        let key = try NIOSSLPrivateKey(file: directory.appendingPathComponent("server.key").path, format: .pem)
        context = try NIOSSLContext(configuration: .makeServerConfiguration(certificateChain: chain.map { .certificate($0) }, privateKey: .privateKey(key)))
    }

}

#if os(Linux)
final class StreamingPrivateCATests: XCTestCase {
    func testTheStreamSocketTrustsAPrivateCAOnlyWhenItIsGivenAndCheckingTheHostStaysOn() async throws {
        let authority = try ServerCertificate.good.make()
        let gateway = try Gateway(tls: authority.context)
        defer { gateway.shutdown() }

        // Without the CA the server is not trusted: the stream does not connect (it waits to try again).
        var options = StreamOptions()
        options.maxAttempts = 1
        let untrusted = try gateway.stream("ok", transport: NIOStreamTransport())
        var refused = false

        do {
            for try await event in untrusted {
                if case .message = event { XCTFail("an untrusted server must not be spoken to") }
                if case .reconnecting = event { refused = true; break }
            }
        } catch {
            refused = true
        }

        XCTAssertTrue(refused, "a certificate of an unknown authority is refused")
        await untrusted.close()

        // With it, the same server is trusted and the stream runs over TLS.
        let trusted = try gateway.stream("ok", transport: NIOStreamTransport(trustedCertificates: authority.ca))
        var quote = false

        for try await event in trusted {
            if case .message(.quote) = event { quote = true; break }
        }

        XCTAssertTrue(quote)
        await trusted.close()
    }

    #if !canImport(Security)
    func testTheRequestsOfTheClientCannotTrustAPrivateCAOnLinuxAndSaySoAtOnce() throws {
        let authority = try ServerCertificate.good.make()

        XCTAssertThrowsError(try TradersPostClient(token: "t", trustedCertificates: authority.ca)) { error in
            XCTAssertEqual((error as? TradersPostError)?.kind, .configuration)
        }
    }
    #endif
}
#endif

// A private authority is added to what is trusted, and nothing else is given up: the certificate still has to name the host that was
// asked, and another authority's is still refused. Each case is run against a real TLS server.

private enum ServerCertificate: CaseIterable {
    case good, anotherHost, unknownAuthority

    private static let lock = NSLock()
    nonisolated(unsafe) private static var made: [ServerCertificate: ThrowawayCA] = [:]

    /// Made once for the whole run: the keys take far longer to make than a case takes to run.
    func make() throws -> ThrowawayCA {
        Self.lock.lock()
        defer { Self.lock.unlock() }

        if let authority = Self.made[self] { return authority }

        let authority = try generate()
        Self.made[self] = authority

        return authority
    }

    private func generate() throws -> ThrowawayCA {
        switch self {
        case .good: try ThrowawayCA()
        case .anotherHost: try ThrowawayCA(names: "DNS:other.example,IP:10.255.255.1")
        case .unknownAuthority: try ThrowawayCA(signedByAnother: true)
        }
    }
}

/// Both ways of naming the server: a certificate is checked against an address and against a name by different code.
private let hosts = ["127.0.0.1", "localhost"]

private final class HTTPSResponder: ChannelInboundHandler, @unchecked Sendable {
    typealias InboundIn = HTTPServerRequestPart
    typealias OutboundOut = HTTPServerResponsePart

    private let received: Received

    init(_ received: Received) {
        self.received = received
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        guard case .end = unwrapInboundIn(data) else { return }

        received.add()
        let body = #"{"error":"invalid_grant"}"#
        let headers = HTTPHeaders([("Content-Type", "application/json"), ("Content-Length", "\(body.utf8.count)"), ("Connection", "close")])
        context.write(wrapOutboundOut(.head(HTTPResponseHead(version: .http1_1, status: .badRequest, headers: headers))), promise: nil)
        var buffer = context.channel.allocator.buffer(capacity: body.utf8.count)
        buffer.writeString(body)
        context.write(wrapOutboundOut(.body(.byteBuffer(buffer))), promise: nil)
        context.writeAndFlush(wrapOutboundOut(.end(nil)), promise: nil)
    }
}

private final class Received: @unchecked Sendable {
    private let lock = NSLock()
    private var number = 0

    var count: Int {
        lock.lock()
        defer { lock.unlock() }

        return number
    }

    func add() {
        lock.lock()
        number += 1
        lock.unlock()
    }
}

/// Answers every request it is sent with a 400, and counts them: a refused certificate means none arrived.
private final class HTTPSServer: @unchecked Sendable {
    let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
    let channel: any Channel
    let received = Received()

    init(tls: NIOSSLContext) throws {
        let received = self.received
        channel = try ServerBootstrap(group: group)
            .serverChannelOption(ChannelOptions.socketOption(.so_reuseaddr), value: 1)
            .childChannelInitializer { channel in
                do {
                    try channel.pipeline.syncOperations.addHandler(NIOSSLServerHandler(context: tls))
                    try channel.pipeline.syncOperations.configureHTTPServerPipeline()
                    try channel.pipeline.syncOperations.addHandler(HTTPSResponder(received))
                } catch {
                    return channel.eventLoop.makeFailedFuture(error)
                }

                return channel.eventLoop.makeSucceededVoidFuture()
            }
            .bind(host: "127.0.0.1", port: 0)
            .wait()
    }

    var port: Int { channel.localAddress?.port ?? 0 }

    func shutdown() {
        try? channel.close().wait()
        try? group.syncShutdownGracefully()
    }
}

final class CertificateRefusalTests: XCTestCase {
    /// True when the stream spoke to the server: its `hello` arrived.
    private func spoke(_ certificate: ServerCertificate, host: String, _ transport: (TrustedCertificates) -> any StreamTransport) async throws -> Bool {
        let authority = try certificate.make()
        let gateway = try Gateway(tls: authority.context)
        defer { gateway.shutdown() }
        let stream = try gateway.stream("ok", host: host, transport: transport(authority.ca))
        var spoke = false

        do {
            for try await event in stream {
                if case .message = event { spoke = true; break }
                if case .reconnecting = event { break }
            }
        } catch {}

        await stream.close()

        return spoke
    }

    private func assertStream(_ transport: (TrustedCertificates) -> any StreamTransport) async throws {
        for host in hosts {
            for certificate in ServerCertificate.allCases {
                let spoke = try await spoke(certificate, host: host, transport)
                print("TLS stream \(host) \(certificate): \(spoke ? "accepted" : "refused")")
                XCTAssertEqual(spoke, certificate == .good, "\(host) \(certificate)")
            }
        }
    }

    #if os(Linux)
    func testTheNIOStreamRefusesAnotherHostAndAnUnknownAuthority() async throws {
        try await assertStream { NIOStreamTransport(trustedCertificates: $0) }
    }
    #endif

    #if canImport(Security)
    func testTheURLSessionStreamRefusesAnotherHostAndAnUnknownAuthority() async throws {
        try await assertStream { URLSessionStreamTransport(trustedCertificates: $0) }
    }

    /// A request of the client, its request for a streaming session (another `URLSession`), a session of the caller given the
    /// SDK's delegate, and OAuth.
    func testEveryRequestRefusesAnotherHostAndAnUnknownAuthority() async throws {
        for host in hosts {
            for certificate in ServerCertificate.allCases {
                let authority = try certificate.make()
                        let server = try HTTPSServer(tls: authority.context)
                defer { server.shutdown() }
                let url = URL(string: "https://\(host):\(server.port)")!
                let client = try TradersPostClient(token: "t", baseURL: url, timeout: 10, trustedCertificates: authority.ca)
                let own = URLSession(configuration: .ephemeral, delegate: authority.ca.sessionDelegate(), delegateQueue: nil)
                defer { own.invalidateAndCancel() }
                let theirs = try TradersPostClient(token: "t", baseURL: url, timeout: 10, session: own)
                var config = OAuthConfig(clientID: "c", trustedCertificates: authority.ca)
                config.tokenEndpoint = url.absoluteString + "/oauth/token"
                let oauth = try OAuth(config)

                let calls: [(String, () async throws -> Void)] = [
                    ("request", { _ = try await client.account.get() }),
                    ("streaming session", { _ = try await client.streaming.open() }),
                    ("session of the caller", { _ = try await theirs.account.get() }),
                    ("OAuth", { _ = try await oauth.refresh(refreshToken: "r") }),
                ]

                for (name, call) in calls {
                    let before = server.received.count
                    var said = "no error"

                    do { try await call() } catch { said = "\(error)" }

                    let accepted = server.received.count > before
                    print("TLS \(name) \(host) \(certificate): \(accepted ? "accepted" : "refused")")
                    XCTAssertEqual(accepted, certificate == .good, "\(name) \(host) \(certificate): \(said)")
                }
            }
        }
    }
    #endif
}
