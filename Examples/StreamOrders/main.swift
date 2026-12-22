import Foundation
import TradersPost

// The token is read from the TRADERSPOST_TOKEN environment variable and needs the stream:trading scope.
let client = try TradersPostClient()

// Orders and positions arrive on the trading endpoint: a snapshot first, then each change as it happens.
let stream = client.stream(.trading, subscriptions: [.ordersAndPositions()])

do {
    for try await event in stream {
        switch event {
        case let .message(.snapshot(snapshot)):
            switch snapshot.items {
            case let .orders(orders): print("snapshot of", orders.count, "orders")
            case let .positions(positions): print("snapshot of", positions.count, "positions")
            }
        case let .message(.order(update)):
            print(update.event, update.order.symbol, update.order.status, update.order.filledQuantity)
        case let .message(.position(update)):
            print("position", update.change.symbol, update.change.quantity)
        case let .message(.error(refused)):
            // A command was refused; the stream ends by itself only when no subscription is left.
            print("refused:", refused.code, refused.message)
        case let .reconnecting(reconnect):
            // The stream reconnects by itself and sends a new snapshot: replace what you hold.
            print("reconnecting in", reconnect.delay, "seconds")
        default:
            break
        }
    }
} catch let error as TradersPostStreamError {
    // A refusal that repeating cannot change: the token lost its scope, or a newer connection replaced this one.
    print("the stream ended:", error.kind, error.closeCode ?? 0, error.message)
    throw error
}
