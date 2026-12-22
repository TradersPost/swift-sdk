import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

extension TradersPostClient {
    /// A client set up from the environment, **for development, tests and the CI of your own application**: `TRADERSPOST_TOKEN`,
    /// `TRADERSPOST_BASE_URL` (the API) and `TRADERSPOST_GATEWAY_URL` (the stream gateway) are read now, and nothing else. An argument
    /// you pass wins over its variable, and an empty variable counts as unset. An application that serves customers uses
    /// `TradersPostClient(token:)`, which reads only `TRADERSPOST_TOKEN`, so a variable in a shell can never move it off production.
    ///
    ///     // TRADERSPOST_TOKEN=... TRADERSPOST_BASE_URL=https://api.dev.example TRADERSPOST_GATEWAY_URL=wss://stream.dev.example swift test
    ///     let client = try TradersPostClient.fromEnvironment()
    ///
    /// - Throws: `TradersPostError` of kind `.configuration` for a variable that is not a URL, and for what the plain initializer throws.
    public static func fromEnvironment(
        token: String? = nil,
        tokenProvider: TokenProvider? = nil,
        baseURL: URL? = nil,
        timeout: TimeInterval = 30,
        session: URLSession? = nil,
        userAgentSuffix: String? = nil,
        trustedCertificates: TrustedCertificates? = nil,
        gatewayURL: String? = nil,
        responseObserver: (@Sendable (ResponseInfo) -> Void)? = nil,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) throws -> TradersPostClient {
        func variable(_ name: String) -> String? {
            guard let value = environment[name]?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty else { return nil }

            return value
        }

        var base = baseURL

        if base == nil, let text = variable("TRADERSPOST_BASE_URL") {
            guard let url = URL(string: text), url.scheme != nil, url.host != nil else {
                throw TradersPostError.configuration("TRADERSPOST_BASE_URL is not a URL.")
            }

            base = url
        }

        return try TradersPostClient(
            token: tokenProvider == nil ? token ?? variable(tokenEnvironmentVariable) : token,
            tokenProvider: tokenProvider,
            baseURL: base,
            timeout: timeout,
            session: session,
            userAgentSuffix: userAgentSuffix,
            trustedCertificates: trustedCertificates,
            gatewayURL: gatewayURL ?? variable("TRADERSPOST_GATEWAY_URL"),
            responseObserver: responseObserver
        )
    }
}
