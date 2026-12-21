import Foundation
import TradersPost

// 1. Options: the addresses are only ever what you pass, and a private certificate authority is trusted besides the system's. Requests
//    take a certificate on Apple platforms; on Linux add the CA to the system store and leave `trustedCertificates` out.
let certificates = try TrustedCertificates(contentsOf: URL(fileURLWithPath: "/path/to/dev-ca.pem"))

let staging = try TradersPostClient(
    token: "test-token",
    baseURL: URL(string: "https://api.dev.example.test")!,
    trustedCertificates: certificates,
    gatewayURL: "wss://stream.dev.example.test"
)

// 2. For development, tests and the CI of your own app: TRADERSPOST_TOKEN, TRADERSPOST_BASE_URL and TRADERSPOST_GATEWAY_URL, read only
//    when you call this (an argument still wins; an empty variable is not set).
let fromEnvironment = try TradersPostClient.fromEnvironment(timeout: 10)

print(try await staging.account.get().name)
print(try await fromEnvironment.account.get().name)
