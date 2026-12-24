import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Options of one call: the last argument of every operation, after its own arguments.
///
///     let order = try await client.orders.create(
///         id: connectionAccountId,
///         body: body,
///         options: RequestOptions(timeout: 5, headers: ["X-Trace-Id": trace])
///     )
///
/// The client never retries, so there is no option to. To cancel a call, cancel the task that runs it.
public struct RequestOptions: Sendable {
    /// This call's deadline in seconds, for the headers and for the body: it replaces the `timeout` of the client for this call.
    public var timeout: TimeInterval?

    /// For a write: the `Idempotency-Key` to send, instead of a random one. The `idempotencyKey:` argument of a write, when given, wins. An empty key counts as none: a random one is sent. A key holds visible ASCII and spaces only: any other throws `.invalidArgument`, with nothing sent. A repeated `strategies.rotateWebhook` does not answer the URL again: it throws `secret_not_replayed`, and `strategies.getWebhook` reads it.
    /// A read or a dry run refuses it: the call throws a `TradersPostError` of kind `.invalidArgument`, it is not silently ignored.
    public var idempotencyKey: String?

    /// Extra request headers, for example a trace id. `Authorization`, `Content-Type`, `Accept`, `User-Agent`, `Host` and `Idempotency-Key` cannot be set
    /// here (use `userAgentSuffix` of the client to add to the User-Agent, `idempotencyKey` for the last one): naming one throws a `TradersPostError` of kind `.invalidArgument`.
    public var headers: [String: String]

    /// Called with the status, the headers and the request id of the answer of this call.
    public var onResponse: (@Sendable (ResponseInfo) -> Void)?

    public init(
        timeout: TimeInterval? = nil,
        idempotencyKey: String? = nil,
        headers: [String: String] = [:],
        onResponse: (@Sendable (ResponseInfo) -> Void)? = nil
    ) {
        self.timeout = timeout
        self.idempotencyKey = idempotencyKey
        self.headers = headers
        self.onResponse = onResponse
    }

    /// The headers a caller cannot set, lowercased.
    static let reserved: Set<String> = ["authorization", "content-type", "accept", "user-agent", "idempotency-key", "host"]

    /// Refuses what cannot be sent, before anything is.
    func validate(write: Bool) throws {
        if let timeout, !(timeout > 0 && timeout.isFinite) {
            throw TradersPostError(kind: .invalidArgument, message: "options.timeout must be more than 0 seconds.")
        }

        if idempotencyKey != nil, !write {
            throw TradersPostError(kind: .invalidArgument, message: "options.idempotencyKey is for a write: this call is a read or a dry run, which sends no Idempotency-Key.")
        }

        for name in headers.keys {
            if Self.reserved.contains(name.lowercased()) {
                throw TradersPostError(kind: .invalidArgument, message: "options.headers cannot set \(name): the client owns it" + (name.lowercased() == "idempotency-key" ? " (use options.idempotencyKey)." : "."))
            }

            // By scalar: "\r\n" is one `Character`, equal to neither of the two.
            if name.isEmpty || !name.unicodeScalars.allSatisfy({ ("!"..."~").contains($0) && $0 != ":" }) {
                throw TradersPostError(kind: .invalidArgument, message: "options.headers has an invalid header name.")
            }
        }

        for value in headers.values where !Self.isHeaderValue(value) {
            throw TradersPostError(kind: .invalidArgument, message: "options.headers has a value that is not printable ASCII.")
        }
    }

    /// Whether a header can carry this text as it is: printable ASCII. Without a word, Foundation drops a header with a line break and
    /// cuts one short at its first character that is not ASCII, and the request would go out with that.
    static func isHeaderValue(_ value: String) -> Bool {
        value.unicodeScalars.allSatisfy { (" "..."~").contains($0) }
    }
}

/// What one call asked for, carried to where its request is built.
struct CallScope: Sendable {
    @TaskLocal static var current: CallScope?

    var timeout: TimeInterval?
    var headers: [String: String]
    var onResponse: (@Sendable (ResponseInfo) -> Void)?
}
