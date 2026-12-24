import Foundation

/// What a stream is set up with. Every value has a default that follows the protocol; a test shortens the times.
public struct StreamOptions: Sendable {
    /// How many events wait for the consumer before the reading from the socket pauses (see "Backpressure" in the README). 1000.
    public var queueLimit = 1_000
    /// Reconnect after `4409` (a newer connection replaced this one). Off by default: that connection is the one you want.
    public var reconnectWhenReplaced = false
    /// Give up after this many failed attempts in a row (the stream then fails). Nil: never, which is what a stream that should run
    /// for hours wants.
    public var maxAttempts: Int?
    /// Seconds between the `ping` commands, 20.
    public var pingInterval: TimeInterval = 20
    /// Seconds of silence after which the connection is taken for dead, 60.
    public var silenceTimeout: TimeInterval = 60
    /// Seconds before the end of the session at which it is renewed, 180.
    public var renewBefore: TimeInterval = 180
    /// The first back-off, and its limit, in seconds: `min(max, first * 2^attempt)` plus up to `jitter` seconds. 1, 30, 1.
    public var firstBackoff: TimeInterval = 1
    public var maxBackoff: TimeInterval = 30
    public var jitter: TimeInterval = 1
    /// The shortest wait before any reconnect, 1 second: after a clean close, a connection that closes at once, `Retry-After: 0`
    /// or a `firstBackoff` of 0 as well, so a stream never loops on the API.
    public var minReconnectDelay: TimeInterval = 1
    /// A connection that stayed up this long after its `hello` starts the back-off again from the first, and nothing else does. 30 seconds.
    public var stableAfter: TimeInterval = 30
    /// A number in `0..<1`, for the jitter. Replace it to make a test deterministic.
    public var random: @Sendable () -> Double = { Double.random(in: 0..<1) }

    public init() {}
}

/// Why a connection ended and the stream is about to connect again.
public enum StreamDisconnect: Sendable {
    /// The server closed it, with a close code when it sent one.
    case closed(code: Int?, reason: String?)
    /// Nothing arrived for `silenceTimeout`.
    case silence
    /// The connection failed: a transport error, or no connection at all.
    case failed(String)
    /// The upgrade was refused with an HTTP status (503 and 429 say how long to wait).
    case refused(status: Int?)
    /// A session could not be opened (REST), for a reason that may pass.
    case session(String)
}

/// The stream will connect again after `delay` seconds.
public struct StreamReconnect: Sendable {
    /// 1 for the first retry after a connection that stayed up.
    public let attempt: Int
    public let delay: TimeInterval
    public let cause: StreamDisconnect
    /// What was thrown when the session or the connection could not be opened (a token provider that failed is the `underlying` of a
    /// `TradersPostError`); nil for a socket that was closed.
    public let error: (any Error)?
}

/// Why a stream that did not fail ended.
public enum StreamEnd: Sendable {
    /// The server closed it as idle (`4410`) with nothing subscribed. With a subscription the stream connects again instead.
    case idle(reason: String?)
}

/// What a stream yields: the messages, and the changes of the connection between them.
public enum StreamEvent: Sendable {
    /// A message. After a reconnect, the first is `hello` again, then the snapshots: replace what you hold.
    case message(StreamMessage)
    /// The connection ended and the stream will connect again.
    case reconnecting(StreamReconnect)
    /// The stream is over (no more events): it ended by itself and not by a failure or by `close()`.
    case ended(StreamEnd)
}

/// A stream failed for good. `closeCode` is the close code when the server closed the connection.
public struct TradersPostStreamError: Error, Sendable, LocalizedError, CustomStringConvertible {
    public enum Kind: Sendable, Hashable {
        /// `4403`: access was removed (a revoked token, a scope that was removed).
        case accessRemoved
        /// `4400`: the server refused a frame as not JSON: a bug of the client.
        case protocolError
        /// `4409`: a newer connection replaced this one.
        case replaced
        /// A session could not be opened and retrying cannot help (the token, a scope, `streaming_not_available`).
        case session
        /// The session has no endpoint for this stream: the token lacks its scope, or (the trading endpoint) none of its accounts carries orders and positions.
        /// TradersPost Paper carries quotes only, so a Paper-only session has the market endpoint and no trading endpoint.
        case noScope
        /// There is no WebSocket transport (a platform that is neither Apple nor Linux), or the server did not speak the protocol.
        case unavailable
        /// `maxAttempts` failed attempts in a row.
        case gaveUp
        /// A command the stream cannot send: `update` of a subscription that is not on it or with a change that does not fit it, or
        /// `resync` on the market stream.
        case invalidCommand
        /// The server refused a `subscribe` and no other subscription is accepted or waiting for its answer: the stream would deliver
        /// nothing. `subscription` says which; the `.message(.error)` of the refusal comes just before.
        case subscriptionRefused
    }

    public let kind: Kind
    public let closeCode: Int?
    public let message: String
    public let underlying: (any Error)?
    /// The refused subscription, for `.subscriptionRefused`.
    public let subscription: StreamSubscriptionHandle?

    public init(kind: Kind, message: String, closeCode: Int? = nil, underlying: (any Error)? = nil, subscription: StreamSubscriptionHandle? = nil) {
        self.subscription = subscription
        self.kind = kind
        self.message = message
        self.closeCode = closeCode
        self.underlying = underlying
    }

    /// The API's problem code when a session could not be opened (`no_streamable_accounts`, `streaming_not_available`,
    /// `insufficient_scope`, `invalid_token`, ...): what tells a missing scope from an account that cannot stream. Nil for any other kind.
    public var code: String? { (underlying as? TradersPostError)?.code }

    /// The HTTP status of the answer when a session could not be opened, or when the gateway refused the connection.
    public var status: Int? { (underlying as? TradersPostError)?.status ?? (underlying as? StreamHandshakeFailure)?.status }

    /// The id to quote to TradersPost support when a session could not be opened.
    public var requestId: String? { (underlying as? TradersPostError)?.requestId }

    public var errorDescription: String? { description }
    public var description: String { "TradersPostStreamError(\(kind)): \(message)" }
}

/// Thrown by a transport that cannot work here (no WebSocket library): the stream stops with `TradersPostStreamError.unavailable`.
public struct StreamTransportUnavailable: Error, Sendable {
    public let message: String

    public init(_ message: String) {
        self.message = message
    }
}
