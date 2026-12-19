import Foundation
import TradersPostGenerated

let token = ProcessInfo.processInfo.environment["TRADERSPOST_TOKEN"] ?? ""
let configuration = TradersPostGeneratedAPIConfiguration(customHeaders: ["Authorization": "Bearer \(token)"])

let strategies = try await StrategiesAPI.strategiesList(owned: true, apiConfiguration: configuration)
print(strategies)
