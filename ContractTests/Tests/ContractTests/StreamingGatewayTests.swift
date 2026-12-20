import XCTest
import Foundation
import TradersPost

#if canImport(Darwin)
// The URLSession transport against a real socket: a local gateway (var/sdk-qa/swift/fake_gateway.py PORT LOG) whose scenario is
// chosen by the ticket. Skipped unless STREAM_GATEWAY_PORT is set.
final class StreamingGatewayTests: XCTestCase {
    private func stream(_ scenario: String, subscriptions: [StreamSubscription] = [.quotes(["AAPL"])]) throws -> TradersPostStream {
        guard let port = ProcessInfo.processInfo.environment["STREAM_GATEWAY_PORT"] else { throw XCTSkip("STREAM_GATEWAY_PORT is not set") }
        let unique = UUID().uuidString.prefix(6)
        let json = """
        {"subprotocol":"traderspost.v1","endpoints":{"market":{"url":"ws://127.0.0.1:\(port)/stream/market","ticket":"\(scenario)-\(unique)","expires_at":"2099-01-01T00:00:00Z"}},"accounts":[],"limits":{"max_connections":2,"max_subscriptions":25,"max_symbols":100,"max_message_bytes":16384}}
        """
        let session = try CodableHelper().jsonDecoder.decode(StreamingSession.self, from: Data(json.utf8))
        var options = StreamOptions()
        options.firstBackoff = 0.1

        return TradersPostStream(endpoint: .market, subscriptions: subscriptions, options: options, sessions: { session }, transport: URLSessionStreamTransport(), clock: SystemStreamClock())
    }

    func testItConnectsSubscribesAndReceivesQuotesAndUnknownTypes() async throws {
        let stream = try stream("ok")
        var types: [String] = []

        for try await event in stream {
            guard case let .message(message) = event else { continue }
            if case let .unknown(unknown) = message, let type = unknown.type { types.append(type) }
            if case .quote = message { types.append("quote") }
            if types.contains("brand_new_type") { break }
        }

        XCTAssertTrue(types.contains("brand_new_type"))
        await stream.close()
    }

    func testTheCloseCodeOfARevokedConnectionSurvivesTheAppleTransport() async throws {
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
        let stream = try stream("close4410")
        var ended = false

        for try await event in stream {
            if case .ended = event { ended = true }
        }

        XCTAssertTrue(ended)
    }
}
#endif
