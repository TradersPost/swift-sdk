import Foundation
import TradersPost

// The token is read from the TRADERSPOST_TOKEN environment variable.
let client = try TradersPostClient()

let strategies = try await client.strategies.list(owned: true)
for strategy in strategies.data {
    print(strategy.name, strategy.enabled)
}
