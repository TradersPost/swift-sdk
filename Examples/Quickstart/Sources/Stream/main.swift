import Foundation
import TradersPost

// The token is read from the TRADERSPOST_TOKEN environment variable.
let client = try TradersPostClient()

// The WebSocket is URLSessionWebSocketTask on Apple platforms and SwiftNIO on Linux: nothing to choose.
let stream = client.stream(.market, subscriptions: [.quotes(["AAPL", "MSFT"])])

for try await event in stream {
    switch event {
    case let .message(.quote(quote)):
        print(quote.quote.symbol, quote.quote.last ?? "-")
    case let .reconnecting(reconnect):
        print("reconnecting in", reconnect.delay, "seconds")
    default:
        break
    }
}
