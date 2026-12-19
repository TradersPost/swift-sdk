import Foundation
import TradersPost

let token = ProcessInfo.processInfo.environment["TRADERSPOST_TOKEN"] ?? ""
let client = TradersPostClient(token: token)

let strategies = try await client.strategies.list(owned: true)
print(strategies)
