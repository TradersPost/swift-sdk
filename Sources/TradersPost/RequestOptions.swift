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

    /// For a write: the `Idempotency-Key` to send, instead of a random one. The `idempotencyKey:` argument of a write, when given, wins.
    /// A read or a dry run refuses it: the call throws a `TradersPostError` of kind `.invalidArgument`, it is not silently ignored.
    public var idempotencyKey: String?

    /// Extra request headers, for example a trace id. `Authorization`, `Content-Type`, `Accept`, `User-Agent` and `Idempotency-Key` cannot be set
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
    static let reserved: Set<String> = ["authorization", "content-type", "accept", "user-agent", "idempotency-key"]

    /// Refuses what cannot be sent, before anything is.
    func validate(write: Bool) throws {
        if let timeout, !(timeout > 0 && timeout.isFinite) {
            throw TradersPostError(kind: .invalidArgument, message: "options.timeout must be more than 0 seconds.")
        }

        if idempotencyKey != nil, !write {
            throw TradersPostError(kind: .invalidArgument, message: "options.idempotencyKey is for a write: this call is a read or a dry run, which sends no Idempotency-Key.")
        }

        if let key = idempotencyKey, key.trimmingCharacters(in: .whitespaces).isEmpty {
            throw TradersPostError(kind: .invalidArgument, message: "options.idempotencyKey must not be empty.")
        }

        for name in headers.keys {
            if Self.reserved.contains(name.lowercased()) {
                throw TradersPostError(kind: .invalidArgument, message: "options.headers cannot set \(name): the client owns it" + (name.lowercased() == "idempotency-key" ? " (use options.idempotencyKey)." : "."))
            }

            if name.isEmpty || name.contains(where: { $0 == "\r" || $0 == "\n" || $0 == ":" }) {
                throw TradersPostError(kind: .invalidArgument, message: "options.headers has an invalid header name.")
            }
        }

        for value in headers.values where value.contains(where: { $0 == "\r" || $0 == "\n" }) {
            throw TradersPostError(kind: .invalidArgument, message: "options.headers has a value with a line break.")
        }
    }
}

/// What one call asked for, carried to where its request is built.
struct CallScope: Sendable {
    @TaskLocal static var current: CallScope?

    var timeout: TimeInterval?
    var headers: [String: String]
    var onResponse: (@Sendable (ResponseInfo) -> Void)?
}
