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
    /// TradersPost's own quote feeds to take quotes from (`massive`, `traderspost`; the `hello` lists them), instead of or besides accounts.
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

    static func unsubscribe(id: String, subscriptionId: String) -> String {
        encode(["op": "unsubscribe", "id": id, "subscription_id": subscriptionId])
    }

    static func resync(id: String, subscriptionId: String, account: String?) -> String {
        var body: [String: Any] = ["op": "resync", "id": id, "subscription_id": subscriptionId]

        if let account { body["connection_account_id"] = account }

        return encode(body)
    }

    static func modify(id: String, subscriptionId: String, change: StreamSubscriptionChange) -> String {
        var body: [String: Any] = ["op": "modify", "id": id, "subscription_id": subscriptionId]

        if !change.addSymbols.isEmpty { body["add_symbols"] = change.addSymbols }
        if !change.removeSymbols.isEmpty { body["remove_symbols"] = change.removeSymbols }
        if !change.addAccounts.isEmpty { body["add_accounts"] = change.addAccounts }
        if !change.removeAccounts.isEmpty { body["remove_accounts"] = change.removeAccounts }

        return encode(body)
    }
}

/// A subscription of a live stream, as `subscribe` hands it back: the stable name to `update`, `unsubscribe` or look for it by. The
/// server's own `subscription_id` changes with every connection; this does not.
public struct StreamSubscriptionHandle: Sendable, Hashable {
    /// The number of the subscription on its stream, in the order they were added (the initial ones from 1).
    public let number: Int

    /// The handle of the subscription the stream was made with at `position` (from 1, in the order of `subscriptions:`).
    public init(number position: Int) {
        number = position
    }
}

/// A change to a subscription of a live stream: symbols of a quotes subscription, or accounts of a subscription that names them.
public struct StreamSubscriptionChange: Sendable, Hashable {
    public var addSymbols: [String]
    public var removeSymbols: [String]
    public var addAccounts: [String]
    public var removeAccounts: [String]

    public init(addSymbols: [String] = [], removeSymbols: [String] = [], addAccounts: [String] = [], removeAccounts: [String] = []) {
        self.addSymbols = addSymbols
        self.removeSymbols = removeSymbols
        self.addAccounts = addAccounts
        self.removeAccounts = removeAccounts
    }
}
