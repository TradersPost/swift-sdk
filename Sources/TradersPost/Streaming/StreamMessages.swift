import Foundation

// MARK: lenient enums

/// A string enum that keeps a value this version does not know instead of failing: `.unrecognized("the_value")`.
public protocol LenientStringEnum: Sendable, Hashable, Codable, RawRepresentable where RawValue == String {
    init(rawValue: String)
}

extension LenientStringEnum {
    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        self.init(rawValue: container.decodeNil() ? "" : try container.decode(String.self))
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }
}

/// The state of one upstream connection of a stream (`account.status`, `source.status`).
public enum StreamState: LenientStringEnum {
    case connecting, open, reconnecting, closed
    case unrecognized(String)

    public var rawValue: String {
        switch self {
        case .connecting: "connecting"
        case .open: "open"
        case .reconnecting: "reconnecting"
        case .closed: "closed"
        case let .unrecognized(value): value
        }
    }

    public init(rawValue: String) {
        switch rawValue {
        case "connecting": self = .connecting
        case "open": self = .open
        case "reconnecting": self = .reconnecting
        case "closed": self = .closed
        default: self = .unrecognized(rawValue)
        }
    }
}

/// Why an upstream connection failed.
public enum StreamFailureReason: LenientStringEnum {
    case authFailed, connectionLimit, insufficientSubscription, symbolLimit, misconfigured, invalidMessage, upstream, sessionUnavailable, accessRevoked
    case unrecognized(String)

    public var rawValue: String {
        switch self {
        case .authFailed: "auth_failed"
        case .connectionLimit: "connection_limit"
        case .insufficientSubscription: "insufficient_subscription"
        case .symbolLimit: "symbol_limit"
        case .misconfigured: "misconfigured"
        case .invalidMessage: "invalid_message"
        case .upstream: "upstream"
        case .sessionUnavailable: "session_unavailable"
        case .accessRevoked: "access_revoked"
        case let .unrecognized(value): value
        }
    }

    public init(rawValue: String) {
        switch rawValue {
        case "auth_failed": self = .authFailed
        case "connection_limit": self = .connectionLimit
        case "insufficient_subscription": self = .insufficientSubscription
        case "symbol_limit": self = .symbolLimit
        case "misconfigured": self = .misconfigured
        case "invalid_message": self = .invalidMessage
        case "upstream": self = .upstream
        case "session_unavailable": self = .sessionUnavailable
        case "access_revoked": self = .accessRevoked
        default: self = .unrecognized(rawValue)
        }
    }
}

/// What happened to an order, in an `order` message (and what `StreamSubscription.events` narrows to).
public enum StreamOrderEvent: LenientStringEnum {
    case created, updated, partiallyFilled, filled, canceled, rejected, expired, replaced
    case unrecognized(String)

    public var rawValue: String {
        switch self {
        case .created: "created"
        case .updated: "updated"
        case .partiallyFilled: "partially_filled"
        case .filled: "filled"
        case .canceled: "canceled"
        case .rejected: "rejected"
        case .expired: "expired"
        case .replaced: "replaced"
        case let .unrecognized(value): value
        }
    }

    public init(rawValue: String) {
        switch rawValue {
        case "created": self = .created
        case "updated": self = .updated
        case "partially_filled": self = .partiallyFilled
        case "filled": self = .filled
        case "canceled": self = .canceled
        case "rejected": self = .rejected
        case "expired": self = .expired
        case "replaced": self = .replaced
        default: self = .unrecognized(rawValue)
        }
    }
}

/// Why a snapshot was sent.
public enum StreamSnapshotReason: LenientStringEnum {
    case subscribe, upstreamReconnected, clientRequested, accessChanged
    case unrecognized(String)

    public var rawValue: String {
        switch self {
        case .subscribe: "subscribe"
        case .upstreamReconnected: "upstream_reconnected"
        case .clientRequested: "client_requested"
        case .accessChanged: "access_changed"
        case let .unrecognized(value): value
        }
    }

    public init(rawValue: String) {
        switch rawValue {
        case "subscribe": self = .subscribe
        case "upstream_reconnected": self = .upstreamReconnected
        case "client_requested": self = .clientRequested
        case "access_changed": self = .accessChanged
        default: self = .unrecognized(rawValue)
        }
    }
}

// MARK: shared pieces

/// A connection account as a stream message names it.
public struct StreamAccountRef: Sendable, Hashable, Codable {
    public let connectionAccountId: String
    public let mode: TradingMode
    public let brokerSlug: String
    public let platformBrokerSlug: String

    enum CodingKeys: String, CodingKey {
        case connectionAccountId = "connection_account_id"
        case mode
        case brokerSlug = "broker_slug"
        case platformBrokerSlug = "platform_broker_slug"
    }
}

/// An account of `hello`: the channels it carries on this endpoint.
public struct StreamHelloAccount: Sendable, Hashable, Codable {
    public let connectionAccountId: String
    public let mode: TradingMode
    public let brokerSlug: String
    public let platformBrokerSlug: String
    public let channels: [StreamChannel]

    enum CodingKeys: String, CodingKey {
        case connectionAccountId = "connection_account_id"
        case mode
        case brokerSlug = "broker_slug"
        case platformBrokerSlug = "platform_broker_slug"
        case channels
    }
}

/// A market data feed of TradersPost (`massive`, `traderspost`) a socket may take quotes from.
public struct StreamHelloSource: Sendable, Hashable, Codable {
    public let source: String
    public let channels: [StreamChannel]
}

public struct StreamHelloLimits: Sendable, Hashable, Codable {
    public let maxSubscriptions: Int
    public let maxSymbols: Int
    public let maxMessageBytes: Int

    enum CodingKeys: String, CodingKey {
        case maxSubscriptions = "max_subscriptions"
        case maxSymbols = "max_symbols"
        case maxMessageBytes = "max_message_bytes"
    }
}

// MARK: messages

/// The first message of every connection.
public struct StreamHello: Sendable, Hashable, Codable {
    public let ts: Date
    public let sessionId: String
    /// When the session of this connection ends unless it is renewed (the client renews it before). Nil when the gateway's value is
    /// missing or cannot be read: nothing is renewed then, and the stream reconnects when the gateway closes the connection.
    public let expiresAt: Date?
    public let heartbeatIntervalMs: Int
    public let limits: StreamHelloLimits
    public let accounts: [StreamHelloAccount]
    public let sources: [StreamHelloSource]

    enum CodingKeys: String, CodingKey {
        case ts
        case sessionId = "session_id"
        case expiresAt = "expires_at"
        case heartbeatIntervalMs = "heartbeat_interval_ms"
        case limits, accounts, sources
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        ts = try c.decode(Date.self, forKey: .ts)
        sessionId = try c.decode(String.self, forKey: .sessionId)
        expiresAt = try? c.decode(Date.self, forKey: .expiresAt)
        heartbeatIntervalMs = try c.decode(Int.self, forKey: .heartbeatIntervalMs)
        limits = try c.decode(StreamHelloLimits.self, forKey: .limits)
        accounts = try c.decodeIfPresent([StreamHelloAccount].self, forKey: .accounts) ?? []
        sources = try c.decodeIfPresent([StreamHelloSource].self, forKey: .sources) ?? []
    }
}

/// A symbol a `subscribe` did not take.
public struct StreamRejectedSymbol: Sendable, Hashable, Codable {
    public let symbol: String
    public let code: String
}

/// The answer to a `subscribe`: keep `subscriptionId` to change or stop the subscription.
public struct StreamSubscribed: Sendable, Hashable, Codable {
    public let ts: Date
    public let id: String
    public let subscriptionId: String
    public let channels: [StreamChannel]
    public let rejectedSymbols: [StreamRejectedSymbol]
    public let minIntervalMs: Int?

    enum CodingKeys: String, CodingKey {
        case ts, id, channels
        case subscriptionId = "subscription_id"
        case rejectedSymbols = "rejected_symbols"
        case minIntervalMs = "min_interval_ms"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        ts = try c.decode(Date.self, forKey: .ts)
        id = try c.decode(String.self, forKey: .id)
        subscriptionId = try c.decode(String.self, forKey: .subscriptionId)
        channels = try c.decodeIfPresent([StreamChannel].self, forKey: .channels) ?? []
        rejectedSymbols = try c.decodeIfPresent([StreamRejectedSymbol].self, forKey: .rejectedSymbols) ?? []
        minIntervalMs = try c.decodeIfPresent(Int.self, forKey: .minIntervalMs)
    }
}

public struct StreamUnsubscribed: Sendable, Hashable, Codable {
    public let ts: Date
    /// The id of the `unsubscribe` that asked for it, absent when the server ended the subscription (no account left).
    public let id: String?
    public let subscriptionId: String

    enum CodingKeys: String, CodingKey {
        case ts, id
        case subscriptionId = "subscription_id"
    }
}

public struct StreamModified: Sendable, Hashable, Codable {
    public let ts: Date
    public let id: String
    public let subscriptionId: String
    public let rejectedSymbols: [StreamRejectedSymbol]

    enum CodingKeys: String, CodingKey {
        case ts, id
        case subscriptionId = "subscription_id"
        case rejectedSymbols = "rejected_symbols"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        ts = try c.decode(Date.self, forKey: .ts)
        id = try c.decode(String.self, forKey: .id)
        subscriptionId = try c.decode(String.self, forKey: .subscriptionId)
        rejectedSymbols = try c.decodeIfPresent([StreamRejectedSymbol].self, forKey: .rejectedSymbols) ?? []
    }
}

/// The answer to a renewal: the session now ends at `expiresAt`.
public struct StreamReauthorized: Sendable, Hashable, Codable {
    public let ts: Date
    public let id: String?
    public let expiresAt: Date

    enum CodingKeys: String, CodingKey {
        case ts, id
        case expiresAt = "expires_at"
    }
}

public struct StreamPong: Sendable, Hashable, Codable {
    public let ts: Date?
    public let id: String?
}

/// An `error` message of the stream: a command was refused and the socket stays open.
public struct StreamErrorMessage: Sendable, Hashable, Codable {
    public struct Detail: Sendable, Hashable, Codable {
        public let field: String
        public let message: String
    }

    public let ts: Date?
    /// The id of the command it answers.
    public let id: String?
    public let code: String
    public let message: String
    public let errors: [Detail]

    enum CodingKeys: String, CodingKey { case ts, id, code, message, errors }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        ts = try c.decodeIfPresent(Date.self, forKey: .ts)
        id = try c.decodeIfPresent(String.self, forKey: .id)
        code = try c.decode(String.self, forKey: .code)
        message = try c.decode(String.self, forKey: .message)
        errors = try c.decodeIfPresent([Detail].self, forKey: .errors) ?? []
    }
}

/// The server is about to close the connection. The client already waits `reconnectAfterMs` (and some jitter) before it connects again.
public struct StreamGoodbye: Sendable, Hashable, Codable {
    public let ts: Date?
    public let reason: String
    public let reconnectAfterMs: Int?

    enum CodingKeys: String, CodingKey {
        case ts, reason
        case reconnectAfterMs = "reconnect_after_ms"
    }
}

/// The accounts the credential may stream changed.
public struct StreamAccessChanged: Sendable, Hashable, Codable {
    public struct Removed: Sendable, Hashable, Codable {
        public let connectionAccountId: String
        public let mode: TradingMode
        public let reason: String

        enum CodingKeys: String, CodingKey {
            case connectionAccountId = "connection_account_id"
            case mode, reason
        }
    }

    public let ts: Date
    public let added: [StreamHelloAccount]
    public let removed: [Removed]
    /// A hash of what the credential may stream: compare for equality only.
    public let grantVersion: Int

    enum CodingKeys: String, CodingKey {
        case ts, added, removed
        case grantVersion = "grant_version"
    }
}

/// Where a quote came from: one of your accounts, or a market data feed of TradersPost.
public struct StreamQuoteSource: Sendable, Hashable, Codable {
    public let connectionAccountId: String?
    public let mode: TradingMode?
    public let brokerSlug: String?
    public let platformBrokerSlug: String?
    /// The id of the market data feed (`massive`), when the quote is from one.
    public let source: String?

    enum CodingKeys: String, CodingKey {
        case connectionAccountId = "connection_account_id"
        case mode
        case brokerSlug = "broker_slug"
        case platformBrokerSlug = "platform_broker_slug"
        case source
    }
}

/// The latest quote of a symbol (quotes are conflated). Prices are strings, as in REST.
public struct StreamQuote: Sendable, Hashable, Codable {
    public let ts: Date
    public let subscriptions: [String]
    public let source: StreamQuoteSource
    public let quote: Quote

    enum CodingKeys: String, CodingKey {
        case ts, subscriptions, source
        case quote = "data"
    }
}

public struct StreamFill: Sendable, Hashable, Codable {
    public let executionId: String?
    public let quantity: String
    public let price: String

    enum CodingKeys: String, CodingKey {
        case executionId = "execution_id"
        case quantity, price
    }
}

/// The complete order after a change, in the shape REST uses.
public struct StreamOrderUpdate: Sendable, Hashable, Codable {
    public let ts: Date
    public let subscriptions: [String]
    public let account: StreamAccountRef
    /// Rises by one for each account and stream on the socket: a gap means something was missed (`resync`).
    public let seq: Int
    public let event: StreamOrderEvent
    public let order: Order
    /// What it filled, when the event is a fill.
    public let fill: StreamFill?

    enum CodingKeys: String, CodingKey {
        case ts, subscriptions, seq, event, fill
        case order = "data"
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(ts, forKey: .ts)
        try c.encode(subscriptions, forKey: .subscriptions)
        try account.encode(to: encoder)
        try c.encode(seq, forKey: .seq)
        try c.encode(event, forKey: .event)
        try c.encode(order, forKey: .order)
        try c.encodeIfPresent(fill, forKey: .fill)
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        ts = try c.decode(Date.self, forKey: .ts)
        subscriptions = try c.decodeIfPresent([String].self, forKey: .subscriptions) ?? []
        account = try StreamAccountRef(from: decoder)
        seq = try c.decode(Int.self, forKey: .seq)
        event = try c.decode(StreamOrderEvent.self, forKey: .event)
        order = try c.decode(Order.self, forKey: .order)
        fill = try c.decodeIfPresent(StreamFill.self, forKey: .fill)
    }
}

/// What changed in a position.
public struct StreamPositionChange: Sendable, Hashable, Codable {
    public let symbol: String
    public let assetClass: String?
    public let side: PositionSide
    /// Negative for a short.
    public let quantity: String
    public let closed: Bool
    public let averageEntryPrice: String?

    enum CodingKeys: String, CodingKey {
        case symbol, side, quantity, closed
        case assetClass = "asset_class"
        case averageEntryPrice = "average_entry_price"
    }
}

public struct StreamPositionUpdate: Sendable, Hashable, Codable {
    public let ts: Date
    public let subscriptions: [String]
    public let account: StreamAccountRef
    public let seq: Int
    public let change: StreamPositionChange

    enum CodingKeys: String, CodingKey {
        case ts, subscriptions, seq
        case change = "data"
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(ts, forKey: .ts)
        try c.encode(subscriptions, forKey: .subscriptions)
        try account.encode(to: encoder)
        try c.encode(seq, forKey: .seq)
        try c.encode(change, forKey: .change)
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        ts = try c.decode(Date.self, forKey: .ts)
        subscriptions = try c.decodeIfPresent([String].self, forKey: .subscriptions) ?? []
        account = try StreamAccountRef(from: decoder)
        seq = try c.decode(Int.self, forKey: .seq)
        change = try c.decode(StreamPositionChange.self, forKey: .change)
    }
}

/// The full state of the orders or the positions of one account. A large state is cut into `parts` chunks sharing one `seq`: it is
/// whole when all `parts` have arrived. Replace what you hold with it.
public struct StreamSnapshot: Sendable, Hashable, Codable {
    public enum Items: Sendable, Hashable {
        case orders([Order])
        case positions([Position])
    }

    public let ts: Date
    public let subscriptionId: String
    public let account: StreamAccountRef
    public let stream: StreamChannel
    public let seq: Int
    public let asOf: Date
    public let reason: StreamSnapshotReason
    /// The 1-based number of this chunk, and how many there are.
    public let part: Int
    public let parts: Int
    public let items: Items

    enum CodingKeys: String, CodingKey {
        case ts, stream, seq, reason, part, parts
        case subscriptionId = "subscription_id"
        case asOf = "as_of"
        case data
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(ts, forKey: .ts)
        try c.encode(subscriptionId, forKey: .subscriptionId)
        try account.encode(to: encoder)
        try c.encode(stream, forKey: .stream)
        try c.encode(seq, forKey: .seq)
        try c.encode(asOf, forKey: .asOf)
        try c.encode(reason, forKey: .reason)
        try c.encode(part, forKey: .part)
        try c.encode(parts, forKey: .parts)

        switch items {
        case let .orders(orders): try c.encode(orders, forKey: .data)
        case let .positions(positions): try c.encode(positions, forKey: .data)
        }
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        ts = try c.decode(Date.self, forKey: .ts)
        subscriptionId = try c.decode(String.self, forKey: .subscriptionId)
        account = try StreamAccountRef(from: decoder)
        stream = try c.decode(StreamChannel.self, forKey: .stream)
        seq = try c.decode(Int.self, forKey: .seq)
        asOf = try c.decode(Date.self, forKey: .asOf)
        reason = try c.decode(StreamSnapshotReason.self, forKey: .reason)
        part = try c.decodeIfPresent(Int.self, forKey: .part) ?? 1
        parts = try c.decodeIfPresent(Int.self, forKey: .parts) ?? 1

        if stream == .positions {
            items = .positions(try c.decode([Position].self, forKey: .data))
        } else {
            items = .orders(try c.decode([Order].self, forKey: .data))
        }
    }
}

/// One broker's connection (or one of TradersPost's feeds) is down, reconnecting or back. A failing broker never closes your socket.
public struct StreamStatus: Sendable, Hashable, Codable {
    public let ts: Date
    /// The account, for an `account.status`; nil for a `source.status`.
    public let account: StreamAccountRef?
    /// The id of the market data feed, for a `source.status`.
    public let source: String?
    public let channel: StreamChannel
    public let state: StreamState
    public let reason: StreamFailureReason?
    public let since: Date?

    enum CodingKeys: String, CodingKey {
        case ts, source, channel, state, reason, since
        case connectionAccountId = "connection_account_id"
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(ts, forKey: .ts)
        try account?.encode(to: encoder)
        try c.encodeIfPresent(source, forKey: .source)
        try c.encode(channel, forKey: .channel)
        try c.encode(state, forKey: .state)
        try c.encodeIfPresent(reason, forKey: .reason)
        try c.encodeIfPresent(since, forKey: .since)
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        ts = try c.decode(Date.self, forKey: .ts)
        account = c.contains(.connectionAccountId) ? try StreamAccountRef(from: decoder) : nil
        source = try c.decodeIfPresent(String.self, forKey: .source)
        channel = try c.decode(StreamChannel.self, forKey: .channel)
        state = try c.decode(StreamState.self, forKey: .state)
        reason = try c.decodeIfPresent(StreamFailureReason.self, forKey: .reason)
        since = try c.decodeIfPresent(Date.self, forKey: .since)
    }
}

/// A message this version does not know, or one it knows but could not read: the type and the JSON as it came. A stream never fails
/// on one.
public struct StreamUnknownMessage: Sendable, Hashable, Encodable {
    public let type: String?
    public let raw: JSONValue
    /// Why it could not be read, when its type is known.
    public let problem: String?
}

/// A message of the stream.
public enum StreamMessage: Sendable {
    case hello(StreamHello)
    case subscribed(StreamSubscribed)
    case unsubscribed(StreamUnsubscribed)
    case modified(StreamModified)
    case reauthorized(StreamReauthorized)
    case pong(StreamPong)
    case error(StreamErrorMessage)
    case goodbye(StreamGoodbye)
    case accessChanged(StreamAccessChanged)
    case quote(StreamQuote)
    case order(StreamOrderUpdate)
    case position(StreamPositionUpdate)
    case snapshot(StreamSnapshot)
    case accountStatus(StreamStatus)
    case sourceStatus(StreamStatus)
    case unknown(StreamUnknownMessage)
}

extension StreamMessage: Encodable {
    private enum TypeKey: String, CodingKey { case type }

    /// The message as the gateway writes it: its `type` and its members (an unknown one is its JSON as it came). Dates follow the
    /// encoder's `dateEncodingStrategy`; `.iso8601` is what `decode(_:)` reads.
    public func encode(to encoder: Encoder) throws {
        if case let .unknown(message) = self {
            return try message.raw.encode(to: encoder)
        }

        let (type, payload): (String, any Encodable) = switch self {
        case let .hello(value): ("hello", value)
        case let .subscribed(value): ("subscribed", value)
        case let .unsubscribed(value): ("unsubscribed", value)
        case let .modified(value): ("modified", value)
        case let .reauthorized(value): ("reauthorized", value)
        case let .pong(value): ("pong", value)
        case let .error(value): ("error", value)
        case let .goodbye(value): ("goodbye", value)
        case let .accessChanged(value): ("access.changed", value)
        case let .quote(value): ("quote", value)
        case let .order(value): ("order", value)
        case let .position(value): ("position", value)
        case let .snapshot(value): ("snapshot", value)
        case let .accountStatus(value): ("account.status", value)
        case let .sourceStatus(value): ("source.status", value)
        case let .unknown(value): ("unknown", value)
        }

        var container = encoder.container(keyedBy: TypeKey.self)
        try container.encode(type, forKey: .type)
        try payload.encode(to: encoder)
    }
}

extension StreamMessage {
    /// Reads one text frame of the stream, as the stream does: a message it does not know, or cannot read, is `.unknown` with the JSON.
    /// For a test, or to replay messages you stored.
    public static func decode(_ text: String) -> StreamMessage {
        StreamMessageParser.parse(text, decoder: JSONDecoder.forStream())
    }
}

enum StreamMessageParser {
    private struct Envelope: Decodable {
        let type: String?
    }

    static func parse(_ text: String, decoder: JSONDecoder) -> StreamMessage {
        let data = Data(text.utf8)
        let type = (try? decoder.decode(Envelope.self, from: data))?.type

        do {
            switch type {
            case "hello": return .hello(try decoder.decode(StreamHello.self, from: data))
            case "subscribed": return .subscribed(try decoder.decode(StreamSubscribed.self, from: data))
            case "unsubscribed": return .unsubscribed(try decoder.decode(StreamUnsubscribed.self, from: data))
            case "modified": return .modified(try decoder.decode(StreamModified.self, from: data))
            case "reauthorized": return .reauthorized(try decoder.decode(StreamReauthorized.self, from: data))
            case "pong": return .pong(try decoder.decode(StreamPong.self, from: data))
            case "error": return .error(try decoder.decode(StreamErrorMessage.self, from: data))
            case "goodbye": return .goodbye(try decoder.decode(StreamGoodbye.self, from: data))
            case "access.changed": return .accessChanged(try decoder.decode(StreamAccessChanged.self, from: data))
            case "quote": return .quote(try decoder.decode(StreamQuote.self, from: data))
            case "order": return .order(try decoder.decode(StreamOrderUpdate.self, from: data))
            case "position": return .position(try decoder.decode(StreamPositionUpdate.self, from: data))
            case "snapshot": return .snapshot(try decoder.decode(StreamSnapshot.self, from: data))
            case "account.status": return .accountStatus(try decoder.decode(StreamStatus.self, from: data))
            case "source.status": return .sourceStatus(try decoder.decode(StreamStatus.self, from: data))
            default: return unknown(type: type, data: data, problem: nil, decoder: decoder)
            }
        } catch {
            return unknown(type: type, data: data, problem: String(describing: error), decoder: decoder)
        }
    }

    static func unknown(type: String?, data: Data, problem: String?, decoder: JSONDecoder) -> StreamMessage {
        let raw = (try? decoder.decode(JSONValue.self, from: data)) ?? .string(String(decoding: data, as: UTF8.self))

        return .unknown(StreamUnknownMessage(type: type, raw: raw, problem: problem))
    }
}
