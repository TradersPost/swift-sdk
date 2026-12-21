import Foundation
import TradersPost

// The token is read from the TRADERSPOST_TOKEN environment variable.
let client = try TradersPostClient()

let strategies = try await client.strategies.list(owned: true)
for strategy in strategies.data {
    print(strategy.id, strategy.name)
}

// The connection account the order would go to.
if let account = ProcessInfo.processInfo.environment["TRADERSPOST_CONNECTION_ACCOUNT_ID"] {
    let order = CreateOrderInput(symbol: "AAPL", side: .buy, quantity: "1", orderType: .market)

    do {
        // A dry run: nothing is sent to the broker, and it takes no idempotency key.
        let plan = try await client.orders.previewCreate(id: account, body: order)
        print(plan.mode, "warnings:", plan.warnings, "blocked by:", plan.blockedBy)
    } catch let error as TradersPostError {
        // `kind` says what went wrong; `status`, `code` and `requestId` are there when the API answered.
        print(error.kind, error.status ?? 0, error.code ?? "-", error.message)
        throw error
    }
}
