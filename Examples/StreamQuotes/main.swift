import Foundation
import TradersPost

// The token is read from the TRADERSPOST_TOKEN environment variable and needs the stream:market scope.
let client = try TradersPostClient()

// The WebSocket is URLSessionWebSocketTask on Apple platforms and SwiftNIO on Linux: nothing to choose.
let stream = client.stream(.market, subscriptions: [.quotes(["AAPL", "BTC-USD"])])

do {
    for try await event in stream {
        switch event {
        case let .message(.quote(quote)):
            print(quote.quote.symbol, quote.quote.bid ?? "-", quote.quote.ask ?? "-")
        case let .message(.error(refused)):
            // A command was refused; the stream ends by itself only when no subscription is left.
            print("refused:", refused.code, refused.message)
        case let .message(.unknown(message)):
            print("a message this version does not know:", message.type ?? "?")
        case let .reconnecting(reconnect):
            print("reconnecting in", reconnect.delay, "seconds")
        default:
            break
        }
    }
} catch let error as TradersPostStreamError {
    print("the stream ended:", error.kind, error.message)
    throw error
}
