import Foundation

/// The two endpoints of the streaming API. Each speaks the same protocol and carries other channels: `market` carries `quotes`,
/// `trading` carries `orders` and `positions`. They are independent: use one stream for each.
public enum StreamEndpoint: String, Sendable, Hashable, CaseIterable {
    case market
    case trading
}

/// What a transport is asked to connect: where, with which subprotocol, and the ticket that is the credential of this one connection.
/// The ticket is sent as `Authorization: Bearer <ticket>` on the upgrade request. It is never part of the description of the value, so
/// it cannot end up in a log line.
public struct StreamConnectRequest: Sendable, CustomStringConvertible, CustomReflectable {
    public let url: URL
    public let subprotocol: String
    public let ticket: String

    public init(url: URL, subprotocol: String, ticket: String) {
        self.url = url
        self.subprotocol = subprotocol
        self.ticket = ticket
    }

    /// The header fields of the upgrade request.
    public var headers: [String: String] {
        ["Authorization": "Bearer \(ticket)", "Sec-WebSocket-Protocol": subprotocol]
    }

    public var description: String { "StreamConnectRequest(\(url.absoluteString), \(subprotocol))" }

    /// `dump` shows no ticket either.
    public var customMirror: Mirror { Mirror(self, children: ["url": url, "subprotocol": subprotocol]) }
}

/// What a connection hands over next.
public enum StreamFrame: Sendable {
    /// A text frame, which is a JSON message.
    case text(String)
    /// A binary frame. The protocol has none: it is surfaced as an unknown message.
    case binary(Data)
    /// The server closed the connection (or it was closed): the WebSocket close code, when there was one, and its reason.
    case closed(code: Int?, reason: String?)
}

/// Why a connection could not be opened: the upgrade was answered with a status other than 101. `retryAfter` is the `Retry-After`
/// of the answer (seconds), which a `503` and a `429` carry.
public struct StreamHandshakeFailure: Error, Sendable, CustomStringConvertible {
    public let status: Int?
    public let retryAfter: TimeInterval?
    public let message: String

    public init(status: Int?, retryAfter: TimeInterval? = nil, message: String) {
        self.status = status
        self.retryAfter = retryAfter
        self.message = message
    }

    public var description: String { "WebSocket handshake failed" + (status.map { " (HTTP \($0))" } ?? "") + ": " + message }
}

/// One open WebSocket. A transport hands one out per connection.
///
/// `receive()` is pull-based: the next frame is read when it is asked for, so a consumer that is slow stops the reading and the
/// socket's own buffers fill (the server closes a connection that does not read with `4509`). It must return `.closed` or throw once
/// the connection is closed, and it must also return or throw promptly when `close` was called, although the client does not rely
/// on that: it stops waiting for `receive()` when it closes.
public protocol StreamConnection: Sendable {
    /// The subprotocol the server picked, when the transport can tell.
    var negotiatedSubprotocol: String? { get }

    func receive() async throws -> StreamFrame
    func send(_ text: String) async throws

    /// Closes the connection with a close code. Idempotent.
    func close(code: Int, reason: String) async
}

/// Opens WebSocket connections. The core package has one for Apple platforms (`URLSessionStreamTransport`); `NIOStreamTransport` is
/// the one of Linux. A test passes a fake.
public protocol StreamTransport: Sendable {
    /// Connects, or throws: `StreamHandshakeFailure` when the server answered the upgrade with a status other than 101, any other
    /// error when there was no answer.
    func connect(_ request: StreamConnectRequest) async throws -> any StreamConnection
}

/// A source of time, so a test needs no real waiting. `sleep` throws `CancellationError` when its task is cancelled.
public protocol StreamClock: Sendable {
    var now: Date { get }
    func sleep(for seconds: TimeInterval) async throws
}

/// The real clock.
public struct SystemStreamClock: StreamClock {
    public init() {}

    public var now: Date { Date() }

    public func sleep(for seconds: TimeInterval) async throws {
        guard seconds > 0 else {
            try Task.checkCancellation()
            return
        }

        try await Task.sleep(nanoseconds: UInt64(min(seconds, 86_400) * 1_000_000_000))
    }
}
