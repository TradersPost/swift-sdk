import XCTest
import Foundation
import TradersPost
import TradersPostNIO

// The NIO transport against a real socket: the local gateway (var/sdk-qa/swift/fake_gateway.py PORT LOG). Skipped unless
// STREAM_GATEWAY_HOST (host:port) is set.
final class StreamingNIOTests: XCTestCase {
    private func stream(_ scenario: String) throws -> TradersPostStream {
        guard let address = ProcessInfo.processInfo.environment["STREAM_GATEWAY_HOST"] else { throw XCTSkip("STREAM_GATEWAY_HOST is not set") }
        let json = """
        {"subprotocol":"traderspost.v1","endpoints":{"market":{"url":"ws://\(address)/stream/market","ticket":"\(scenario)-\(UUID().uuidString.prefix(6))","expires_at":"2099-01-01T00:00:00Z"}},"accounts":[],"limits":{"max_connections":2,"max_subscriptions":25,"max_symbols":100,"max_message_bytes":16384}}
        """
        let session = try CodableHelper().jsonDecoder.decode(StreamingSession.self, from: Data(json.utf8))
        var options = StreamOptions()
        options.firstBackoff = 0.1

        return TradersPostStream(endpoint: .market, subscriptions: [.quotes(["AAPL"])], options: options, sessions: { session }, transport: NIOStreamTransport(), clock: SystemStreamClock())
    }

    func testItReceivesQuotesAndUnknownTypes() async throws {
        let stream = try stream("ok")
        var seen = Set<String>()

        for try await event in stream {
            guard case let .message(message) = event else { continue }
            if case let .unknown(unknown) = message, let type = unknown.type { seen.insert(type) }
            if case .quote = message { seen.insert("quote") }
            if seen.contains("brand_new_type") { break }
        }

        XCTAssertTrue(seen.contains("brand_new_type"))
        await stream.close()
    }

    func testTheCloseCodeOfARevokedConnectionIsKept() async throws {
        let stream = try stream("close4403")

        do {
            for try await _ in stream {}
            XCTFail("expected the stream to fail")
        } catch let error as TradersPostStreamError {
            XCTAssertEqual(error.kind, .accessRemoved)
            XCTAssertEqual(error.closeCode, 4403)
        }
    }

    func testIdleEndsTheStreamCleanly() async throws {
        var ended = false

        for try await event in try stream("close4410") {
            if case .ended = event { ended = true }
        }

        XCTAssertTrue(ended)
    }
}
