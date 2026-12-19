import Foundation

/// The version of this SDK, sent in the User-Agent.
public let tradersPostSDKVersion = "0.1.0"

extension TradersPostAPIConfiguration {
    /// The User-Agent every request made with `init(token:)` carries.
    public static let userAgent = "traderspost-swift/\(tradersPostSDKVersion)"

    /// A configuration that authenticates with a personal API token or OAuth access token and identifies this SDK
    /// (`User-Agent: traderspost-swift/<version>`). Build a `TradersPostAPIConfiguration` yourself to control every header.
    public convenience init(token: String, basePath: String = "https://api.traderspost.io") {
        self.init(
            basePath: basePath,
            customHeaders: ["Authorization": "Bearer \(token)", "User-Agent": TradersPostAPIConfiguration.userAgent]
        )
    }
}
