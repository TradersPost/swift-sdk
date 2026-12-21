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
        /// 402: the plan does not include the call.
        case paymentRequired
        /// 403: the token cannot do this (`requiredScopes` of the problem, when it lists them).
        case permission
        /// 404: there is no such thing for this account.
        case notFound
        /// 409: the call conflicts with the state of the thing, or with a call that is still running under the same idempotency key.
        case conflict
        /// 422: the request is not valid; `fieldErrors` says which fields.
        case validation
        /// 429: too many requests; `retryAfter` says how long the API asks to wait.
        case rateLimited
        /// 5xx: the API or a broker behind it failed.
        case server
        /// 400: the request is not valid.
        case badRequest
        /// Any other status that is not a success (405, 410, 413, ...): the status is kept in `status`.
        case other
        /// No answer: the connection failed (refused, reset, DNS, TLS). `underlying` is the cause.
        case connection
        /// No answer in time: the deadline passed, for the headers or for the body. `underlying` is the cause.
        case timeout
        /// The API answered, but the answer could not be read.
        case decoding
        /// An argument was refused before anything was sent (the request could not be built or encoded).
        case invalidArgument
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
    /// How many seconds the API asks to wait before trying again: `Retry-After` as delta-seconds or as an HTTP date, nil when the
    /// answer has none. The SDK never waits for it: the caller decides.
    public let retryAfter: TimeInterval?
    /// All the headers of the answer, with lowercased names (`idempotent-replayed`, `idempotency-key-kept`, `x-request-id`, ...).
    public let headers: [String: String]
    /// The body of the answer exactly as it came, whatever it was (a problem, a proxy's HTML page); nil when there was no answer.
    public let rawBody: Data?
    /// The `Idempotency-Key` the call was sent with, for a write: send it again with `idempotencyKey:` to repeat the call safely.
    /// Nil for a read and when there was no key.
    public let idempotencyKey: String?
    /// The failure underneath, when there is one (a `URLError` for a connection or timeout error).
    public let underlying: (any Error)?

    /// Advice, not an action: the SDK never retries a call. True only where repeating the same call (with the same `idempotencyKey`
    /// for a write) cannot do it twice and may succeed:
    ///
    /// - a read after a 429, 502, 503 or 504, or when there was no answer (a timeout included);
    /// - a write after a 429, after a 503 with `Retry-After` that does not say `outcome_unknown` and is not `Idempotency-Key-Kept: true`,
    ///   and after a connection that failed before the request was sent (refused, DNS, TLS handshake);
    /// - what reaches a broker (an order, its change, closing a position, and their previews) only after a 429 or a failure before
    ///   the request was sent, never after a 503.
    ///
    /// It is false for a write after a bare 502, 503 or 504, a timeout, a reset, a stalled body, and for every other 4xx. A missed
    /// order is better than a duplicate: after an unknown outcome read the state first.
    public let retryable: Bool

    /// True only for a write that may have been applied, with no definitive answer: a timeout, a lost connection or a stalled body after
    /// the request was sent, a 408, a bare 502, 503 or 504 (a 503 without `Retry-After`, or one that says `outcome_unknown` or
    /// `Idempotency-Key-Kept: true`). Only an order or position write is unknown after any other 5xx: a 500 on another write is a definitive failure, whatever its body says. It is never true for a read, for a 4xx other than 408, or for a failure before the request was sent,
    /// and never together with `retryable`.
    ///
    /// When `outcomeUnknown` is true the call may have been applied: read the state, or repeat it with the same idempotency key; never
    /// repeat it with a new key.
    public let outcomeUnknown: Bool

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
        underlying: (any Error)? = nil,
        rawBody: Data? = nil,
        idempotencyKey: String? = nil,
        retryable: Bool = false,
        outcomeUnknown: Bool = false
    ) {
        self.init(
            kind: kind, status: status, code: code, message: message, problem: problem, requestId: requestId,
            retryAfter: retryAfter, headers: headers, underlying: underlying, outcomeUnknown: outcomeUnknown && !retryable,
            rawBody: rawBody, idempotencyKey: idempotencyKey, retryable: retryable
        )
    }

    init(
        kind: Kind, status: Int?, code: String?, message: String, problem: Problem?, requestId: String?,
        retryAfter: TimeInterval?, headers: [String: String], underlying: (any Error)?, outcomeUnknown: Bool,
        rawBody: Data? = nil, idempotencyKey: String? = nil, retryable: Bool = false
    ) {
        self.rawBody = rawBody
        self.idempotencyKey = idempotencyKey
        self.retryable = retryable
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

    /// True when the request timed out (`kind == .timeout`).
    public var isTimeout: Bool {
        kind == .timeout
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

    /// The one place that decides `retryable` and `outcomeUnknown`. `write` is a call that changes something (it carries an
    /// `Idempotency-Key`), and `brokerOrder` one that reaches a broker (an order, closing a position, and their dry runs), which is held
    /// to the strictest rule. `flagged` is an answer that says `outcome_unknown` itself. The two are never both true.
    static func judge(kind: Kind, status: Int?, retryAfter: TimeInterval?, headers: [String: String], underlying: (any Error)?, flagged: Bool, write: Bool, brokerOrder: Bool) -> (retryable: Bool, outcomeUnknown: Bool) {
        let beforeSend = (underlying as? URLError).map { beforeSendCodes.contains($0.code) } ?? false
        let kept = headers["idempotency-key-kept"]?.lowercased() == "true"
        let retryable: Bool

        switch kind {
        case .rateLimited:
            retryable = true
        case .server:
            if brokerOrder || ![502, 503, 504].contains(status ?? 0) {
                retryable = false
            } else if !write {
                retryable = true
            } else {
                retryable = status == 503 && retryAfter != nil && !flagged && !kept
            }
        case .connection, .timeout:
            guard underlying is URLError else {
                retryable = false
                break
            }

            retryable = write || brokerOrder ? beforeSend : true
        default:
            retryable = false
        }

        // An order or position write that ends in any 5xx or a 408 may have reached the broker, whatever Retry-After or the body say.
        if write, brokerOrder, kind == .server || status == 408 {
            return (false, true)
        }

        guard write, !retryable else { return (retryable, false) }

        let unknown: Bool

        switch kind {
        case .connection, .timeout:
            unknown = !beforeSend
        case .server:
            unknown = [502, 503, 504].contains(status ?? 0) && (flagged || kept || status != 503 || retryAfter == nil)
        default:
            unknown = status == 408
        }

        return (retryable, unknown)
    }

    static func configuration(_ message: String) -> TradersPostError {
        TradersPostError(kind: .configuration, message: message)
    }

    static func unexpected(_ message: String) -> TradersPostError {
        TradersPostError(kind: .decoding, message: message)
    }

    /// Reads what a failed call of the generated code carries: the answer when there was one, else why there was none.
    init(_ failure: ErrorResponse, write: Bool = false, brokerOrder: Bool = false, idempotencyKey: String? = nil) {
        let sent = write ? idempotencyKey : nil
        func judged(_ kind: Kind, _ status: Int?, _ retryAfter: TimeInterval?, _ headers: [String: String], _ underlying: (any Error)?, _ flagged: Bool) -> (retryable: Bool, outcomeUnknown: Bool) {
            TradersPostError.judge(kind: kind, status: status, retryAfter: retryAfter, headers: headers, underlying: underlying, flagged: flagged, write: write, brokerOrder: brokerOrder)
        }

        guard case let .error(_, data, response, underlying) = failure else {
            self.init(kind: .invalidArgument, message: "The request failed.")
            return
        }

        guard let http = response as? HTTPURLResponse else {
            if underlying is URLError {
                let kind: Kind = (underlying as? URLError)?.code == .timedOut ? .timeout : .connection
                let verdict = judged(kind, nil, nil, [:], underlying, false)
                self.init(
                    kind: kind, status: nil, code: nil, message: (kind == .timeout ? "No answer from the API in time: " : "No answer from the API: ") + underlying.localizedDescription,
                    problem: nil, requestId: nil, retryAfter: nil, headers: [:], underlying: underlying, outcomeUnknown: verdict.outcomeUnknown,
                    rawBody: nil, idempotencyKey: sent, retryable: verdict.retryable
                )
            } else {
                self.init(
                    kind: .invalidArgument, status: nil, code: nil, message: "The request could not be built: \(underlying)",
                    problem: nil, requestId: nil, retryAfter: nil, headers: [:], underlying: underlying, outcomeUnknown: false,
                    rawBody: nil, idempotencyKey: sent, retryable: false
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
                problem: nil, requestId: headers["x-request-id"], retryAfter: nil, headers: headers, underlying: cause, outcomeUnknown: false,
                rawBody: data, idempotencyKey: sent, retryable: false
            )
            return
        }

        let problem = data.flatMap { try? JSONDecoder().decode(Problem.self, from: $0) }
        let unknown = data.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }?["outcome_unknown"] as? Bool == true
        let kind: Kind
        switch http.statusCode {
        case 401: kind = .authentication
        case 400: kind = .badRequest
        case 402: kind = .paymentRequired
        case 403: kind = .permission
        case 404: kind = .notFound
        case 409: kind = .conflict
        case 422: kind = .validation
        case 429: kind = .rateLimited
        case 500...: kind = .server
        default: kind = .other
        }

        let retryAfter = headers["retry-after"].flatMap(TradersPostError.seconds)

        let verdict = judged(kind, http.statusCode, retryAfter, headers, nil, unknown)

        self.init(
            kind: kind,
            status: http.statusCode,
            code: problem?.code,
            message: problem?.detail ?? problem?.title ?? TradersPostError.plain(status: http.statusCode, body: data),
            problem: problem,
            requestId: problem?.requestId ?? headers["x-request-id"],
            retryAfter: retryAfter,
            headers: headers,
            underlying: nil,
            outcomeUnknown: verdict.outcomeUnknown,
            rawBody: data,
            idempotencyKey: sent,
            retryable: verdict.retryable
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
