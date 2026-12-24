import Foundation

/// A WebSocket gateway to connect streams to instead of the address a session names: a relay, a proxy, a staging or a local gateway.
/// Its scheme, host and port replace those of the session's address, and its path, when it has one, is kept in front of the session's
/// path, the way the path of `baseURL` is kept in front of every request: a gateway at `https://proxy.example/tp` reaches
/// `wss://proxy.example/tp/stream/trading`. `http` and `https` mean `ws` and `wss`.
///
///     let client = try TradersPostClient(gatewayURL: "wss://relay.internal:8443")
///     let proxied = try TradersPostClient(gatewayURL: "https://proxy.example/tp")
///
/// Without the option the stream connects to the address the session names; the environment is never read. The sessions themselves
/// come from `baseURL`.
public struct StreamGateway: Sendable, Hashable {
    /// `ws` or `wss`.
    public let scheme: String
    public let host: String
    public let port: Int?
    /// The path in front of the session's own, without a trailing slash; empty when the gateway has none.
    public let path: String

    /// - Throws: `TradersPostError` of kind `.configuration` for a value that is not a ws, wss, http or https address with a host and
    ///   without a query, fragment or credentials.
    public init(_ value: String) throws {
        let text = value.trimmingCharacters(in: .whitespacesAndNewlines)
        // The value is left out: what is refused may hold a password or a key.
        let invalid = TradersPostError(kind: .configuration, message: "the gateway URL is not a ws, wss, http or https address without a query, fragment or credentials")

        guard let components = URLComponents(string: text),
              let scheme = components.scheme?.lowercased(),
              ["ws", "wss", "http", "https"].contains(scheme),
              let host = components.host, !host.isEmpty,
              components.query == nil, components.fragment == nil,
              components.user == nil, components.password == nil
        else {
            throw invalid
        }

        self.scheme = (scheme == "https" || scheme == "wss") ? "wss" : "ws"
        self.host = host.lowercased()
        self.port = components.port

        var path = components.path
        while path.hasSuffix("/") {
            path.removeLast()
        }
        self.path = path
    }

    /// The gateway to use: the option, else none.
    static func resolve(_ option: String?) throws -> StreamGateway? {
        try option.map { try StreamGateway($0) }
    }

    /// `address` with this gateway's scheme, host and port, and the gateway's path in front of its own.
    func apply(to address: URL) -> URL? {
        guard var components = URLComponents(url: address, resolvingAgainstBaseURL: false) else { return nil }

        components.scheme = scheme
        components.host = host
        components.port = port
        components.path = path + components.path

        return components.url
    }
}
