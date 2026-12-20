import XCTest
import Foundation
import NIOCore
import NIOPosix
import NIOHTTP1
import NIOWebSocket
import TradersPost
import TradersPostNIO

// The two real transports against a real socket: a WebSocket gateway inside the test process (SwiftNIO), whose scenario is chosen by the
// ticket in the Authorization header: ok | close4403 | close4410.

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

    init() throws {
        let upgrader = NIOWebSocketServerUpgrader(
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
        )

        channel = try ServerBootstrap(group: group)
            .serverChannelOption(ChannelOptions.socketOption(.so_reuseaddr), value: 1)
            .childChannelInitializer { channel in
                let config: NIOHTTPServerUpgradeConfiguration = (upgraders: [upgrader], completionHandler: { _ in })

                return channel.pipeline.configureHTTPServerPipeline(withServerUpgrade: config)
            }
            .bind(host: "127.0.0.1", port: 0)
            .wait()
    }

    var port: Int { channel.localAddress?.port ?? 0 }

    func shutdown() {
        try? channel.close().wait()
        try? group.syncShutdownGracefully()
    }

    func stream(_ scenario: String, transport: any StreamTransport) throws -> TradersPostStream {
        let json = """
        {"subprotocol":"traderspost.v1","endpoints":{"market":{"url":"ws://127.0.0.1:\(port)/stream/market","ticket":"\(scenario)-\(UUID().uuidString.prefix(6))","expires_at":"2099-01-01T00:00:00Z"}},"accounts":[],"limits":{"max_connections":2,"max_subscriptions":25,"max_symbols":100,"max_message_bytes":16384}}
        """
        let session = try CodableHelper().jsonDecoder.decode(StreamingSession.self, from: Data(json.utf8))
        var options = StreamOptions()
        options.firstBackoff = 0.1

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

    // 4410 ends the stream without an error.
    var ended = false
    for try await event in try gateway.stream("close4410", transport: transport()) {
        if case .ended = event { ended = true }
    }
    XCTAssertTrue(ended)
}

final class StreamingNIOGatewayTests: XCTestCase {
    func testTheNIOTransportAgainstARealSocket() async throws {
        try await exercise(NIOStreamTransport())
    }
}

#if canImport(Darwin)
final class StreamingURLSessionGatewayTests: XCTestCase {
    func testTheURLSessionTransportAgainstARealSocket() async throws {
        try await exercise(URLSessionStreamTransport())
    }
}
#endif
