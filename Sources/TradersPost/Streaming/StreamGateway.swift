import Foundation

/// A WebSocket gateway to connect streams to instead of the address a session names: a relay, a proxy, a staging or a local gateway.
/// Only its scheme, host and port are used; the path of the session's address is kept. `http` and `https` mean `ws` and `wss`.
///
///     let client = try TradersPostClient(gatewayURL: "wss://relay.internal:8443")
///
/// Without the option the `TRADERSPOST_GATEWAY_URL` environment variable is read. The sessions themselves still come from `baseURL`.
public struct StreamGateway: Sendable, Hashable {
    public static let environmentVariable = "TRADERSPOST_GATEWAY_URL"

    /// `ws` or `wss`.
    public let scheme: String
    public let host: String
    public let port: Int?

    /// - Throws: `TradersPostError` of kind `.configuration` for a value that is not a ws, wss, http or https address with a host and
    ///   without a path, query, fragment or credentials.
    public init(_ value: String) throws {
        let text = value.trimmingCharacters(in: .whitespacesAndNewlines)
        let invalid = TradersPostError(kind: .configuration, message: "the gateway URL \"\(text)\" is not a ws, wss, http or https address without a path")

        guard let components = URLComponents(string: text),
              let scheme = components.scheme?.lowercased(),
              ["ws", "wss", "http", "https"].contains(scheme),
              let host = components.host, !host.isEmpty,
              components.path.isEmpty || components.path == "/",
              components.query == nil, components.fragment == nil,
              components.user == nil, components.password == nil
        else {
            throw invalid
        }

        self.scheme = (scheme == "https" || scheme == "wss") ? "wss" : "ws"
        self.host = host.lowercased()
        self.port = components.port
    }

    /// The gateway to use: the option, else the environment variable, else none.
    static func resolve(_ option: String?) throws -> StreamGateway? {
        if let option {
            return try StreamGateway(option)
        }

        if let value = ProcessInfo.processInfo.environment[environmentVariable], !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return try StreamGateway(value)
        }

        return nil
    }

    /// `address` with this gateway's scheme, host and port, and its own path.
    func apply(to address: URL) -> URL? {
        guard var components = URLComponents(url: address, resolvingAgainstBaseURL: false) else { return nil }

        components.scheme = scheme
        components.host = host
        components.port = port

        return components.url
    }
}
