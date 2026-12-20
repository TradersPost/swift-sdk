import Foundation
import TradersPost
#if !canImport(Darwin)
import TradersPostNIO
#endif

// The token is read from the TRADERSPOST_TOKEN environment variable.
let client = try TradersPostClient()

#if canImport(Darwin)
let stream = client.stream(.market, subscriptions: [.quotes(["AAPL", "MSFT"])])
#else
// Linux has no WebSocket in Foundation: use the NIO transport of the TradersPostNIO product.
let stream = client.stream(.market, subscriptions: [.quotes(["AAPL", "MSFT"])], transport: NIOStreamTransport())
#endif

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
