import Foundation

/// Which accounts a subscription to `orders`, `positions` or an account's `quotes` covers.
public enum StreamAccounts: Sendable, Hashable {
    /// Every account the credential may stream, accounts connected later included (the default).
    case all
    /// These connection accounts.
    case only([String])
}

/// What to receive on one endpoint. A stream sends it after every `hello`, so it is in force again after every reconnect.
///
///     StreamSubscription.quotes(["AAPL", "MSFT"], minIntervalMs: 250)
///     StreamSubscription.ordersAndPositions()
public struct StreamSubscription: Sendable, Hashable {
    public var channels: [StreamChannel]
    public var symbols: [String]
    public var accounts: StreamAccounts
    /// TradersPost market data feeds to take quotes from (`massive`), instead of or besides accounts.
    public var sources: [String]
    public var assetClasses: [String]
    /// Narrows `orders` to some events.
    public var events: [StreamOrderEvent]
    /// At most one quote of a symbol in this many milliseconds (0 to 60000), the latest.
    public var minIntervalMs: Int?

    public init(
        channels: [StreamChannel],
        symbols: [String] = [],
        accounts: StreamAccounts = .all,
        sources: [String] = [],
        assetClasses: [String] = [],
        events: [StreamOrderEvent] = [],
        minIntervalMs: Int? = nil
    ) {
        self.channels = channels
        self.symbols = symbols
        self.accounts = accounts
        self.sources = sources
        self.assetClasses = assetClasses
        self.events = events
        self.minIntervalMs = minIntervalMs
    }

    /// Quotes of `symbols` on the market endpoint.
    public static func quotes(_ symbols: [String], accounts: StreamAccounts = .all, sources: [String] = [], minIntervalMs: Int? = nil) -> StreamSubscription {
        StreamSubscription(channels: [.quotes], symbols: symbols, accounts: accounts, sources: sources, minIntervalMs: minIntervalMs)
    }

    /// Orders, on the trading endpoint.
    public static func orders(accounts: StreamAccounts = .all, assetClasses: [String] = [], events: [StreamOrderEvent] = []) -> StreamSubscription {
        StreamSubscription(channels: [.orders], accounts: accounts, assetClasses: assetClasses, events: events)
    }

    /// Positions, on the trading endpoint.
    public static func positions(accounts: StreamAccounts = .all, assetClasses: [String] = []) -> StreamSubscription {
        StreamSubscription(channels: [.positions], accounts: accounts, assetClasses: assetClasses)
    }

    /// Orders and positions, on the trading endpoint.
    public static func ordersAndPositions(accounts: StreamAccounts = .all, assetClasses: [String] = []) -> StreamSubscription {
        StreamSubscription(channels: [.orders, .positions], accounts: accounts, assetClasses: assetClasses)
    }

    /// The `subscribe` command, as the JSON text to send.
    func command(id: String) -> String {
        var body: [String: Any] = ["op": "subscribe", "id": id, "channels": channels.map(\.rawValue)]

        if !symbols.isEmpty { body["symbols"] = symbols }
        if !sources.isEmpty { body["sources"] = sources }
        if !assetClasses.isEmpty { body["asset_classes"] = assetClasses }
        if !events.isEmpty { body["events"] = events.map(\.rawValue) }
        if let minIntervalMs { body["min_interval_ms"] = minIntervalMs }

        switch accounts {
        case .all:
            break
        case let .only(ids):
            body["accounts"] = ids
        }

        return StreamCommand.encode(body)
    }
}

enum StreamCommand {
    static func encode(_ body: [String: Any]) -> String {
        let data = (try? JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])) ?? Data("{}".utf8)

        return String(decoding: data, as: UTF8.self)
    }

    static func ping(id: String = "p") -> String {
        encode(["op": "ping", "id": id])
    }

    static func reauthorize(id: String, ticket: String) -> String {
        encode(["op": "reauthorize", "id": id, "ticket": ticket])
    }
}
