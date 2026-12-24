import Foundation

/// Which accounts a subscription to `orders`, `positions` or an account's `quotes` covers.
public enum StreamAccounts: Sendable, Hashable {
    /// Every account the credential may stream, accounts connected later included (the default).
    case all
    /// These connection accounts.
    case only([String])

    var canonical: StreamAccounts {
        guard case let .only(ids) = self else { return self }

        return .only(ids.map(StreamAccounts.canonical))
    }

    /// An account id as the API writes it: a UUID in lower case, anything else as it is.
    static func canonical(_ id: String) -> String {
        UUID(uuidString: id) == nil ? id : id.lowercased()
    }
}

/// What to receive on one endpoint. A stream sends it after every `hello`, so it is in force again after every reconnect.
///
///     StreamSubscription.quotes(["AAPL", "MSFT"], minIntervalMs: 250)
///     StreamSubscription.ordersAndPositions()
public struct StreamSubscription: Sendable, Hashable {
    public var channels: [StreamChannel]
    public var symbols: [String]
    /// A UUID here is kept in lower case, as the API writes it: the gateway compares ids exactly, and `UUID.uuidString` is upper case.
    public var accounts: StreamAccounts {
        didSet { accounts = accounts.canonical }
    }
    /// TradersPost's own quote feeds to take quotes from (`massive`, `traderspost`; the `hello` lists them), instead of or besides accounts.
    /// For this, `assetClasses` and `events`, nil (the default) is left out, which the gateway reads as all. An empty list is sent and
    /// refused: it is never read as all.
    public var sources: [String]?
    public var assetClasses: [String]?
    /// Narrows `orders` to some events.
    public var events: [StreamOrderEvent]?
    /// At most one quote of a symbol in this many milliseconds (0 to 60000), the latest.
    public var minIntervalMs: Int?
    /// Set once every account it named was removed: an empty list of accounts is then left out, and the sources are what is asked for.
    var lostAccounts = false

    public init(
        channels: [StreamChannel],
        symbols: [String] = [],
        accounts: StreamAccounts = .all,
        sources: [String]? = nil,
        assetClasses: [String]? = nil,
        events: [StreamOrderEvent]? = nil,
        minIntervalMs: Int? = nil
    ) {
        self.channels = channels
        self.symbols = symbols
        self.accounts = accounts.canonical
        self.sources = sources
        self.assetClasses = assetClasses
        self.events = events
        self.minIntervalMs = minIntervalMs
    }

    /// Quotes of `symbols` on the market endpoint. At least one symbol is required, with `sources` too.
    public static func quotes(_ symbols: [String], accounts: StreamAccounts = .all, sources: [String]? = nil, minIntervalMs: Int? = nil) -> StreamSubscription {
        StreamSubscription(channels: [.quotes], symbols: symbols, accounts: accounts, sources: sources, minIntervalMs: minIntervalMs)
    }

    /// Orders, on the trading endpoint.
    public static func orders(accounts: StreamAccounts = .all, assetClasses: [String]? = nil, events: [StreamOrderEvent]? = nil) -> StreamSubscription {
        StreamSubscription(channels: [.orders], accounts: accounts, assetClasses: assetClasses, events: events)
    }

    /// Positions, on the trading endpoint.
    public static func positions(accounts: StreamAccounts = .all, assetClasses: [String]? = nil) -> StreamSubscription {
        StreamSubscription(channels: [.positions], accounts: accounts, assetClasses: assetClasses)
    }

    /// Orders and positions, on the trading endpoint.
    public static func ordersAndPositions(accounts: StreamAccounts = .all, assetClasses: [String]? = nil) -> StreamSubscription {
        StreamSubscription(channels: [.orders, .positions], accounts: accounts, assetClasses: assetClasses)
    }

    /// Quotes of nothing: the gateway refuses it, and that would end the stream.
    var isEmptyQuotes: Bool {
        channels.contains(.quotes) && symbols.isEmpty
    }

    static let emptyQuotes = TradersPostStreamError(kind: .invalidCommand, message: "A subscription to quotes names at least one symbol: sources do not replace them.")

    /// This subscription with `change` made to its symbols and, when it names them, its accounts.
    func applying(_ change: StreamSubscriptionChange) -> StreamSubscription {
        func changed(_ values: [String], _ add: [String], _ remove: [String]) -> [String] {
            let kept = values.filter { !remove.contains($0) }

            return kept + add.filter { !kept.contains($0) }
        }

        var result = self
        result.symbols = changed(symbols, change.addSymbols, change.removeSymbols)

        if case let .only(ids) = accounts {
            result.accounts = .only(changed(ids, change.addAccounts, change.removeAccounts))
        }

        return result
    }

    /// What is left of a subscription once `gone` can no longer be streamed. The gateway narrows it for good.
    enum Loss {
        /// It names none of them.
        case none
        case narrowed(StreamSubscription)
        /// No account and no source: asking again without accounts would ask for all.
        case everything
    }

    func losing(_ gone: Set<String>) -> Loss {
        guard case let .only(ids) = accounts, ids.contains(where: gone.contains) else { return .none }

        let kept = ids.filter { !gone.contains($0) }

        guard !kept.isEmpty || (channels == [.quotes] && sources?.isEmpty == false) else { return .everything }

        var result = self
        result.accounts = .only(kept)
        result.lostAccounts = kept.isEmpty

        return .narrowed(result)
    }

    /// What makes this subscription's symbols and accounts those of `other`.
    func changes(to other: StreamSubscription) -> StreamSubscriptionChange {
        var change = StreamSubscriptionChange()
        change.addSymbols = other.symbols.filter { !symbols.contains($0) }
        change.removeSymbols = symbols.filter { !other.symbols.contains($0) }

        if case let .only(before) = accounts, case let .only(now) = other.accounts {
            change.addAccounts = now.filter { !before.contains($0) }
            change.removeAccounts = before.filter { !now.contains($0) }
        }

        return change
    }

    /// The `subscribe` command, as the JSON text to send.
    func command(id: String) -> String {
        var body: [String: Any] = ["op": "subscribe", "id": id, "channels": channels.map(\.rawValue)]

        if !symbols.isEmpty { body["symbols"] = symbols }
        if let sources { body["sources"] = sources }
        if let assetClasses { body["asset_classes"] = assetClasses }
        if let events { body["events"] = events.map(\.rawValue) }
        if let minIntervalMs { body["min_interval_ms"] = minIntervalMs }

        switch accounts {
        case .all:
            break
        case let .only(ids):
            if !ids.isEmpty || !lostAccounts { body["accounts"] = ids }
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
