import Foundation

/// The version of this SDK, sent in the User-Agent.
let tradersPostSDKVersion = "0.1.0"

extension TradersPostAPIConfiguration {
    /// The User-Agent every request made through a `TradersPostClient` carries.
    static let userAgent = "traderspost-swift/\(tradersPostSDKVersion)"

    /// A configuration that authenticates with a personal API token or OAuth access token and identifies this SDK
    /// (`User-Agent: traderspost-swift/<version>`).
    convenience init(token: String, basePath: String) {
        self.init(
            basePath: basePath,
            customHeaders: ["Authorization": "Bearer \(token)", "User-Agent": TradersPostAPIConfiguration.userAgent]
        )
    }
}
