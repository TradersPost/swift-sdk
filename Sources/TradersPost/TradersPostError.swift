import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// The one error every call of the client throws.
///
/// `kind` says what went wrong in a way you can branch on, `status` and `code` are the HTTP status and the API's problem code
/// (`not_found`, `validation_failed`, `rate_limited`, ...) when the API answered, and `problem` is the whole answer.
///
/// ```swift
/// do {
///     _ = try await client.strategies.get(id: id)
/// } catch let error as TradersPostError where error.kind == .notFound {
///     print("no such strategy", error.requestId ?? "")
/// }
/// ```
public struct TradersPostError: Error, Sendable, LocalizedError, CustomStringConvertible {
    /// What went wrong.
    public enum Kind: String, Sendable, CaseIterable {
        /// 401: the token is missing, invalid or expired.
        case authentication
        /// 403, or 402 when the plan does not include the call: the token cannot do this.
        case permission
        /// 404: there is no such thing for this account.
        case notFound
        /// 409: the call conflicts with the state of the thing, or with a call that is still running under the same idempotency key.
        case conflict
        /// 422: the request is not valid; `fieldErrors` says which fields.
        case validation
        /// 429: too many requests; `retryAfter` says how long to wait.
        case rateLimited
        /// 5xx: the API or a broker behind it failed.
        case server
        /// Any other 4xx.
        case badRequest
        /// No answer: the connection failed or timed out (`isTimeout`).
        case connection
        /// The API answered, but the answer could not be read.
        case decoding
        /// The request could not be built or encoded, so nothing was sent.
        case invalidRequest
        /// The client was configured wrongly (for example, without a token).
        case configuration
    }

    /// What went wrong.
    public let kind: Kind
    /// The HTTP status, or nil when there was no answer.
    public let status: Int?
    /// The API's problem code (`not_found`, `validation_failed`, `rate_limited`, ...), or nil when there was no problem body.
    public let code: String?
    /// What happened, in a sentence: the problem's `detail`, else its `title`.
    public let message: String
    /// The problem body the API answered with, when it was one.
    public let problem: Problem?
    /// The id to quote to TradersPost support: the problem's `request_id`, else the `X-Request-Id` header.
    public let requestId: String?
    /// How many seconds to wait before trying again, from `Retry-After`.
    public let retryAfter: TimeInterval?
    /// The headers of the answer, with lowercased names (`idempotent-replayed`, `idempotency-key-kept`, `x-request-id`, ...).
    public let headers: [String: String]
    /// The failure underneath, when there is one (a `URLError` for a connection error).
    public let underlying: (any Error)?

    let outcomeUnknown: Bool

    /// Makes an error, for a test double that stands in for the client.
    public init(
        kind: Kind,
        status: Int? = nil,
        code: String? = nil,
        message: String,
        problem: Problem? = nil,
        requestId: String? = nil,
        retryAfter: TimeInterval? = nil,
        headers: [String: String] = [:],
        underlying: (any Error)? = nil
    ) {
        self.init(
            kind: kind, status: status, code: code, message: message, problem: problem, requestId: requestId,
            retryAfter: retryAfter, headers: headers, underlying: underlying, outcomeUnknown: false
        )
    }

    init(
        kind: Kind, status: Int?, code: String?, message: String, problem: Problem?, requestId: String?,
        retryAfter: TimeInterval?, headers: [String: String], underlying: (any Error)?, outcomeUnknown: Bool
    ) {
        self.kind = kind
        self.status = status
        self.code = code
        self.message = message
        self.problem = problem
        self.requestId = requestId
        self.retryAfter = retryAfter
        self.headers = headers
        self.underlying = underlying
        self.outcomeUnknown = outcomeUnknown
    }

    /// The fields a 422 says are not valid.
    public var fieldErrors: [FieldError] {
        (problem?.errors ?? []).compactMap { entry in
            if case let .typeFieldError(error) = entry { return error }
            return nil
        }
    }

    /// True when the request timed out.
    public var isTimeout: Bool {
        (underlying as? URLError)?.code == .timedOut
    }

    /// True when sending the same read again can succeed: a 429, a 502, 503 or 504, or a connection that failed. The client retries
    /// reads on these `maxRetries` times. A write is held to the stricter `isSafeToRetryWrite`.
    public var isRetryable: Bool {
        switch kind {
        case .rateLimited:
            return true
        case .server:
            return [502, 503, 504].contains(status ?? 0)
        case .connection:
            return underlying is URLError
        default:
            return false
        }
    }

    /// True when a write can be sent again with the same idempotency key without the risk of doing it twice: a 429, a 503 that
    /// carries `Retry-After` and does not say the outcome is unknown or the key kept, or a connection that failed before anything
    /// was sent. A bare 502, a 503 without `Retry-After`, a 504 or a timeout may have been applied, so they are never retried.
    public var isSafeToRetryWrite: Bool {
        switch kind {
        case .rateLimited:
            return true
        case .server:
            return status == 503 && retryAfter != nil && !outcomeUnknown && headers["idempotency-key-kept"]?.lowercased() != "true"
        case .connection:
            guard let error = underlying as? URLError else { return false }
            return TradersPostError.beforeSendCodes.contains(error.code)
        default:
            return false
        }
    }

    /// True when a call that reaches a broker (placing, changing or cancelling an order, closing a position) can be sent again with
    /// the same idempotency key: only after a 429 (the API's own limit, nothing reached the broker) or a connection that failed
    /// before anything was sent. Never after a 502, a 503 (even with `Retry-After`), a 504, a timeout, a lost connection or an
    /// `outcome_unknown`: the broker may have the order, and a missed order is better than a duplicate.
    public var isSafeToRetryBrokerOrder: Bool {
        switch kind {
        case .rateLimited:
            return !outcomeUnknown
        case .connection:
            guard let error = underlying as? URLError else { return false }
            return TradersPostError.beforeSendCodes.contains(error.code)
        default:
            return false
        }
    }

    public var errorDescription: String? { description }

    public var description: String {
        var text = "TradersPostError(\(kind.rawValue)"
        if let status { text += ", \(status)" }
        if let code { text += ", \(code)" }
        return text + "): " + message
    }

    /// The connection failures that happen before the request is sent.
    private static let beforeSendCodes: Set<URLError.Code> = [
        .cannotConnectToHost, .cannotFindHost, .dnsLookupFailed, .secureConnectionFailed, .notConnectedToInternet,
    ]

    static func configuration(_ message: String) -> TradersPostError {
        TradersPostError(kind: .configuration, message: message)
    }

    static func unexpected(_ message: String) -> TradersPostError {
        TradersPostError(kind: .decoding, message: message)
    }

    /// Reads what a failed call of the generated code carries: the answer when there was one, else why there was none.
    init(_ failure: ErrorResponse) {
        guard case let .error(_, data, response, underlying) = failure else {
            self.init(kind: .invalidRequest, message: "The request failed.")
            return
        }

        guard let http = response as? HTTPURLResponse else {
            if underlying is URLError {
                self.init(
                    kind: .connection, status: nil, code: nil, message: "No answer from the API: \(underlying.localizedDescription)",
                    problem: nil, requestId: nil, retryAfter: nil, headers: [:], underlying: underlying, outcomeUnknown: false
                )
            } else {
                self.init(
                    kind: .invalidRequest, status: nil, code: nil, message: "The request could not be built: \(underlying)",
                    problem: nil, requestId: nil, retryAfter: nil, headers: [:], underlying: underlying, outcomeUnknown: false
                )
            }
            return
        }

        var headers: [String: String] = [:]
        for (name, value) in http.allHeaderFields {
            headers[String(describing: name).lowercased()] = String(describing: value)
        }

        if (200..<300).contains(http.statusCode) {
            let cause = TradersPostError.cause(of: underlying)
            self.init(
                kind: .decoding, status: http.statusCode, code: nil, message: "The answer could not be read: \(TradersPostError.describe(cause))",
                problem: nil, requestId: headers["x-request-id"], retryAfter: nil, headers: headers, underlying: cause, outcomeUnknown: false
            )
            return
        }

        let problem = data.flatMap { try? JSONDecoder().decode(Problem.self, from: $0) }
        let unknown = data.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }?["outcome_unknown"] as? Bool == true
        let kind: Kind
        switch http.statusCode {
        case 401: kind = .authentication
        case 402, 403: kind = .permission
        case 404: kind = .notFound
        case 409: kind = .conflict
        case 422: kind = .validation
        case 429: kind = .rateLimited
        case 500...: kind = .server
        default: kind = .badRequest
        }

        self.init(
            kind: kind,
            status: http.statusCode,
            code: problem?.code,
            message: problem?.detail ?? problem?.title ?? TradersPostError.plain(status: http.statusCode, body: data),
            problem: problem,
            requestId: problem?.requestId ?? headers["x-request-id"],
            retryAfter: headers["retry-after"].flatMap(TradersPostError.seconds),
            headers: headers,
            underlying: nil,
            outcomeUnknown: unknown
        )
    }

    /// The failure inside the generated code's wrapper, so that what a caller sees is the `DecodingError` and not a type of the plumbing.
    private static func cause(of error: any Error) -> any Error {
        guard let wrapped = error as? DecodableRequestBuilderError else { return error }

        switch wrapped {
        case let .jsonDecoding(error): return error
        case let .generalError(error): return error
        default: return error
        }
    }

    /// A decoding failure in a sentence that names where in the answer it happened (`data[3].side: ...`).
    private static func describe(_ error: any Error) -> String {
        func path(_ context: DecodingError.Context) -> String {
            let keys = context.codingPath.map { $0.intValue.map { "[\($0)]" } ?? "." + $0.stringValue }.joined()
            return (keys.hasPrefix(".") ? String(keys.dropFirst()) : keys) + ": " + context.debugDescription
        }

        guard let error = error as? DecodingError else { return String(describing: error) }

        switch error {
        case let .keyNotFound(key, context): return path(context) + " (missing key `\(key.stringValue)`)"
        case let .valueNotFound(_, context): return path(context)
        case let .typeMismatch(_, context): return path(context)
        case let .dataCorrupted(context): return path(context)
        @unknown default: return String(describing: error)
        }
    }

    /// What to say of an error answer that is not a problem: its status and the start of its body.
    private static func plain(status: Int, body: Data?) -> String {
        guard let body, let text = String(data: body.prefix(300), encoding: .utf8) else { return "HTTP \(status)" }

        let snippet = text.split(whereSeparator: \.isWhitespace).joined(separator: " ")

        return snippet.isEmpty ? "HTTP \(status)" : "HTTP \(status): " + snippet
    }

    /// `Retry-After` as seconds or as an HTTP date.
    private static func seconds(_ value: String) -> TimeInterval? {
        if let seconds = TimeInterval(value.trimmingCharacters(in: .whitespaces)) {
            return seconds >= 0 && seconds.isFinite ? seconds : nil
        }

        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "GMT")
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"

        return formatter.date(from: value).map { max($0.timeIntervalSinceNow, 0) }
    }
}
