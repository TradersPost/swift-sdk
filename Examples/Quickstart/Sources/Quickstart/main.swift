import Foundation
import TradersPost

let token = ProcessInfo.processInfo.environment["TRADERSPOST_TOKEN"] ?? ""
let configuration = TradersPostAPIConfiguration(token: token)

let strategies = try await StrategiesAPI.strategiesList(owned: true, apiConfiguration: configuration)
print(strategies)
