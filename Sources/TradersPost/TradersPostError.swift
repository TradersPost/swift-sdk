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
        /// No whole answer: the connection failed (refused, reset, DNS, TLS), before the answer or part way through it, or the HTTP client
        /// did. `underlying` is the cause; what a client of your own raised is only named in `message`.
        case connection
        /// No whole answer in time: the deadline passed, for the headers or for the body. `underlying` is the cause.
        case timeout
        /// The API answered, but the answer could not be read.
        case decoding
        /// A write was applied, and its answer does not hold the secret it should (a rotation with no URL, as the answer to a repeated
        /// `Idempotency-Key` is): `code` is `secret_not_replayed`. Read the secret; do not write again with a new key.
        case secretNotReplayed
        /// An argument was refused before anything was sent (the request could not be built or encoded).
        case invalidArgument
        /// The client was configured wrongly (for example, without a token).
        case configuration
    }

    /// What went wrong.
    public let kind: Kind
    /// The HTTP status, or nil when none arrived. An answer that began and was cut off may still have one.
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
    /// The body of the answer as it came. Nil on every error of a successful (2xx) answer that is a secret: the webhook address of a
    /// strategy (read or rotated) and a stream session. Of a compressed error answer that could not be unpacked it may be empty, partial
    /// or still packed (on Linux it is nil).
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
    /// - a write after a 429, after a 503 with `Retry-After`, and after a connection that failed before the request was sent (refused, DNS, TLS handshake),
    ///   which the SDK can tell on Apple platforms only: on Linux such a write is `outcomeUnknown`;
    /// - what reaches a broker (an order, its change, closing a position, and their previews) only after a 429 or a failure before
    ///   the request was sent, never after a 503.
    ///
    /// Through a `session:` of yours, a write that got no answer is never retryable: the SDK cannot see what the session already sent.
    ///
    /// It is false for every write whose answer says `outcome_unknown: true` or `Idempotency-Key-Kept: true`, for a write after a bare 502, 503 or 504, for an order or position write after any `5xx`, a timeout, a reset, a stalled body, and for every other 4xx. A missed
    /// order is better than a duplicate: after an unknown outcome read the state first.
    public let retryable: Bool

    /// True only for a write that may have been applied, with no definitive answer: a timeout, a lost connection or a stalled body after
    /// the request was sent, a 408, a bare 502, 503 or 504 (a 503 without `Retry-After`), and any `5xx` of an order or position write, whatever
    /// `Retry-After` or the body say (another write is not unknown after any other 5xx by itself). It is true on any status when the answer to a write says
    /// `outcome_unknown: true` or carries `Idempotency-Key-Kept: true`, when its error answer was cut off, after a 5xx whose compressed body could not be read, and for a 409 that names no `code` or names
    /// `idempotency_in_progress` (its key is in progress or kept: that answer does not say whether the first call was applied). Through a
    /// `session:` of yours it is true for every write that got no answer. Otherwise it is never true for a 4xx other than 408; it is never true for a read, a preview (dry run) or a failure
    /// before the request was sent (which only the SDK's own session can tell, and on Linux not even that one), and never together with `retryable`.
    ///
    /// When `outcomeUnknown` is true the call may have been applied: read the state, or repeat it with the same idempotency key; never
    /// repeat it with a new key.
    public let outcomeUnknown: Bool

    /// The call failed because the `tokenProvider` gave no token: a stream that was connected tries it again.
    var fromTokenProvider = false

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
        .serverCertificateHasBadDate, .serverCertificateUntrusted, .serverCertificateHasUnknownRoot, .serverCertificateNotYetValid,
    ]

    /// Whether a failure with this code may be what a request that was already sent ends with. Foundation on Linux sends a `POST` or
    /// `DELETE` again when the reused connection it was sent on dies, and the failure of the reconnect (refused, a name that no longer
    /// resolves, a certificate) is then all the call tells. So there no code says that a write was not sent: only `NeverSent` does.
    private static func mayFollowASend(_ code: URLError.Code) -> Bool {
        #if canImport(FoundationNetworking)
        return true
        #else
        // A network can be lost after the request has left: only the task's metrics (`NeverSent`) say that it had not.
        return code == .notConnectedToInternet
        #endif
    }

    /// The one place that decides `retryable` and `outcomeUnknown`. `write` is a call that changes something (it carries an
    /// `Idempotency-Key`), and `brokerOrder` one that reaches a broker (an order, closing a position, and their dry runs), which is held
    /// to the strictest rule. `flagged` is an answer that says `outcome_unknown` itself. The two are never both true.
    static func judge(kind: Kind, status: Int?, retryAfter: TimeInterval?, headers: [String: String], underlying: (any Error)?, flagged: Bool, write: Bool, brokerOrder: Bool, callerSession: Bool = false) -> (retryable: Bool, outcomeUnknown: Bool) {
        // A session of the caller may send a write again by itself (a `URLProtocol` of theirs, or Foundation on a connection that died),
        // and then the error of the last attempt says nothing of the first: its codes never say that a write was not sent.
        let beforeSend = !(write && callerSession) && ((underlying as? URLError).map { failure in
            NeverSent.marked(failure) || (beforeSendCodes.contains(failure.code) && !(write && mayFollowASend(failure.code)))
        } ?? false)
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
                retryable = status == 503 && retryAfter != nil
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

        // What the answer to a write says is unknown is unknown, whatever the status, and so is a write whose key the API says it kept
        // (`Idempotency-Key-Kept: true`): it may have been saved. A preview is not a write.
        if write, flagged || kept {
            return (false, true)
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
            unknown = [502, 503, 504].contains(status ?? 0) && (status != 503 || retryAfter == nil)
        default:
            unknown = status == 408
        }

        return (retryable, unknown)
    }

    /// The status the generated code gives a request it could not build, which was therefore not sent.
    private static let notBuilt = 415

    /// Nil when the answer to a rotation has a URL to use, or is not an answer of the API at all. Else (the URL is missing, null or
    /// empty), whether the answer says it repeats an earlier call.
    static func rotationWithoutURL(_ data: Data?) -> Bool? {
        guard let data, let answer = foreignJSON(data) as? [String: Any] else { return nil }

        let result = answer["result"] as? [String: Any]

        guard (result?["url"] as? String)?.isEmpty ?? true else { return nil }

        return result?["replayed"] as? Bool == true
    }

    static func tokenProvider(_ message: String, underlying: (any Error)? = nil) -> TradersPostError {
        var error = TradersPostError(kind: .configuration, message: message, underlying: underlying)
        error.fromTokenProvider = true

        return error
    }

    /// The deadline of the call passed while the token was waited for: nothing was sent, so repeating it is safe, an order too.
    static func tokenProviderTimedOut(after seconds: TimeInterval, idempotencyKey: String?) -> TradersPostError {
        var error = TradersPostError(
            kind: .timeout, message: "The token provider did not answer within \(seconds) seconds, so nothing was sent.",
            underlying: URLError(.timedOut, userInfo: [NeverSent.key: true]), idempotencyKey: idempotencyKey, retryable: true
        )
        error.fromTokenProvider = true

        return error
    }

    static func configuration(_ message: String) -> TradersPostError {
        TradersPostError(kind: .configuration, message: message)
    }

    /// The caller cancelled a write after it may have been sent.
    static func cancelledWrite(status: Int?, idempotencyKey: String?) -> TradersPostError {
        TradersPostError(
            kind: .connection, status: status, code: nil, message: "The call was cancelled before the API's answer was read: it may have been applied.",
            problem: nil, requestId: nil, retryAfter: nil, headers: [:], underlying: CancellationError(), outcomeUnknown: true,
            idempotencyKey: idempotencyKey
        )
    }

    /// An answer of another shape than the call asked for. A write has an `idempotencyKey`, and its outcome is then unknown.
    static func unexpected(_ message: String, idempotencyKey: String? = nil) -> TradersPostError {
        TradersPostError(
            kind: .decoding, status: nil, code: nil, message: message, problem: nil, requestId: nil, retryAfter: nil, headers: [:],
            underlying: nil, outcomeUnknown: idempotencyKey != nil, idempotencyKey: idempotencyKey
        )
    }

    /// Reads what a failed call of the generated code carries: the answer when there was one, else why there was none.
    init(_ failure: ErrorResponse, write: Bool = false, brokerOrder: Bool = false, idempotencyKey: String? = nil, callerSession: Bool = false) {
        let sent = write ? idempotencyKey : nil
        func judged(_ kind: Kind, _ status: Int?, _ retryAfter: TimeInterval?, _ headers: [String: String], _ underlying: (any Error)?, _ flagged: Bool) -> (retryable: Bool, outcomeUnknown: Bool) {
            TradersPostError.judge(kind: kind, status: status, retryAfter: retryAfter, headers: headers, underlying: underlying, flagged: flagged, write: write, brokerOrder: brokerOrder, callerSession: callerSession)
        }

        guard case let .error(code, data, response, underlying) = failure else {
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
            } else if code != TradersPostError.notBuilt || response != nil {
                // The HTTP client failed, so the request may have been sent. What a client of the caller raised is not kept: printing
                // this error would print it.
                let system = [NSPOSIXErrorDomain, "kCFErrorDomainCFNetwork"].contains((underlying as NSError).domain)
                let kept: (any Error)? = system || underlying is CancellationError || underlying is AnswerTooLarge ? underlying : nil
                let raised = underlying as NSError
                let said = (underlying as? AnswerTooLarge)?.description ?? "the HTTP client failed with \(raised.domain) (code \(raised.code))"
                let verdict = judged(.connection, nil, nil, [:], kept, false)
                self.init(
                    kind: .connection, status: nil, code: nil, message: "No answer from the API: \(said)",
                    problem: nil, requestId: nil, retryAfter: nil, headers: [:], underlying: kept, outcomeUnknown: verdict.outcomeUnknown,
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
            // No error of such an answer keeps the body, or a parser's error that may carry it.
            let secret = TradersPostError.answersASecret(http.url?.path ?? "")
            let kept = secret ? nil : data
            let leftOut = secret ? " The body is left out: it holds a secret." : ""

            // The connection failed while the body was read (Foundation on Apple hands over the headers it had with the error): that is
            // no answer that could not be decoded, it is a timeout or a lost connection, as it is before the headers.
            if let transport = underlying as? URLError {
                let kind: Kind = transport.code == .timedOut ? .timeout : .connection
                let verdict = judged(kind, nil, nil, headers, transport, false)
                self.init(
                    kind: kind, status: http.statusCode, code: nil, message: (kind == .timeout ? "No whole answer arrived from the API in time (it had begun): " : "No whole answer arrived from the API (it had begun): ") + transport.localizedDescription + leftOut,
                    problem: nil, requestId: headers["x-request-id"], retryAfter: nil, headers: headers, underlying: transport, outcomeUnknown: verdict.outcomeUnknown,
                    rawBody: kept, idempotencyKey: sent, retryable: verdict.retryable
                )
                return
            }

            if write, http.url?.path.hasSuffix("/rotate-webhook") == true, let rotation = TradersPostError.rotationWithoutURL(data) {
                let replayed = rotation || headers["idempotent-replayed"]?.lowercased() == "true"
                let what = replayed
                    ? "The rotation was already applied, and the answer to a repeated idempotency key leaves out the new URL"
                    : "The API's answer to the rotation had no URL"
                self.init(
                    kind: .secretNotReplayed, status: http.statusCode, code: "secret_not_replayed",
                    message: what + ": read it with client.strategies.getWebhook. Do not rotate again with a new key, which would replace "
                        + "the URL again." + leftOut,
                    problem: nil, requestId: headers["x-request-id"], retryAfter: nil, headers: headers, underlying: nil, outcomeUnknown: false,
                    rawBody: kept, idempotencyKey: sent, retryable: false
                )
                return
            }

            let cause = TradersPostError.cause(of: underlying)
            let problem = secret && !(cause is AnswerTooLarge) ? "The answer could not be read." : "The answer could not be read: \(TradersPostError.describe(cause))"
            self.init(
                kind: .decoding, status: http.statusCode, code: nil, message: problem + leftOut,
                problem: nil, requestId: headers["x-request-id"], retryAfter: nil, headers: headers, underlying: secret ? nil : cause, outcomeUnknown: sent != nil,
                rawBody: kept, idempotencyKey: sent, retryable: false
            )
            return
        }

        let problem = data.flatMap { try? JSONDecoder().decode(Problem.self, from: $0) }
        let answer = data.flatMap { foreignJSON($0) as? [String: Any] }
        // A key in progress or kept (409) does not say whether the first call was applied, so it counts as an answer that says unknown,
        // and so does a 409 that names no code, which may have been that one. An answer whose body was cut off says nothing either.
        // A body that arrived and did not unpack is not cut off: a 4xx still means what its status says, and a 5xx says nothing.
        // `URLSession` hands such a body over with an error, empty, in part or still packed.
        let failed = underlying as? URLError
        let undecoded = failed.map { [.cannotDecodeRawData, .cannotDecodeContentData].contains($0.code) } ?? false
        let packed = !["", "identity"].contains(headers["content-encoding"]?.lowercased() ?? "")
        // Apple's `URLSession` reports no error for an answer of another status than 200 that the connection cut off: it is shorter than
        // its announced length, or, when none was announced (sent in chunks), JSON that does not parse. The second is only likely, so
        // the message still shows what arrived.
        let announced = headers["content-length"].flatMap { Int($0) }
        // A redirect is refused whatever became of its body, which Foundation on Linux does not even hand over: it is not cut off.
        let redirected = (300..<400).contains(http.statusCode)
        let short = !packed && !redirected && data.map { $0.count < announced ?? 0 } ?? false
        let json = headers["content-type"]?.lowercased().contains("json") == true
        let broken = !packed && !redirected && announced == nil && json && data?.isEmpty == false && answer == nil
        let lost = undecoded ? nil : failed
        let cut = !redirected && (lost != nil || short)
        let unread = http.statusCode >= 500 && (undecoded || (packed && answer == nil))
        let named = answer?["code"] as? String ?? ""
        let unknown = cut || broken || unread || answer?["outcome_unknown"] as? Bool == true || (http.statusCode == 409 && (named.isEmpty || named == "idempotency_in_progress"))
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
            message: cut ? "The answer (HTTP \(http.statusCode)) was cut off" + (lost.map { ": \($0.localizedDescription)" } ?? ".")
                : problem?.detail ?? problem?.title ?? TradersPostError.plain(status: http.statusCode, body: data),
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

    /// The operations whose successful answer is a secret, told by their path: the webhook address of a strategy, read or rotated, and
    /// the tickets of a stream session.
    private static func answersASecret(_ path: String) -> Bool {
        ["/webhook", "/rotate-webhook", "/streaming/sessions"].contains { path.hasSuffix($0) }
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

    /// A decoding failure in a sentence that names where in the answer it happened (`data[3].side: ...`), and never what was there.
    private static func describe(_ error: any Error) -> String {
        func path(_ context: DecodingError.Context) -> String {
            location(context) + context.debugDescription
        }

        func location(_ context: DecodingError.Context) -> String {
            let keys = context.codingPath.map { $0.intValue.map { "[\($0)]" } ?? "." + $0.stringValue }.joined()

            return (keys.hasPrefix(".") ? String(keys.dropFirst()) : keys) + ": "
        }

        // A parser quotes what it could not read: of an error that may, only its type is said.
        if let cut = error as? AnswerTooLarge { return cut.description }

        guard let error = error as? DecodingError else { return String(describing: type(of: error)) }

        switch error {
        case let .keyNotFound(key, context): return path(context) + " (missing key `\(key.stringValue)`)"
        case let .valueNotFound(_, context): return path(context)
        case let .typeMismatch(_, context): return path(context)
        case let .dataCorrupted(context): return location(context) + "the value could not be read"
        @unknown default: return "the value could not be read"
        }
    }

    /// What to say of an error answer that is not a problem: its status and the start of its body.
    private static func plain(status: Int, body: Data?) -> String {
        guard let body, let text = String(data: body.prefix(300), encoding: .utf8) else { return "HTTP \(status)" }

        let snippet = text.split(whereSeparator: \.isWhitespace).joined(separator: " ")

        return snippet.isEmpty ? "HTTP \(status)" : "HTTP \(status): " + snippet
    }

    /// `Retry-After` as seconds or as an HTTP date.
    static func seconds(_ value: String) -> TimeInterval? {
        if let seconds = TimeInterval(value.trimmingCharacters(in: .whitespaces)) {
            // A hostile number (1e30, infinity) is the longest wait believed, not a crash or an endless sleep; NaN and a negative are none.
            return seconds >= 0 ? min(seconds, OAuth.maxSeconds) : nil
        }

        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "GMT")
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"

        return formatter.date(from: value).map { min(max($0.timeIntervalSinceNow, 0), OAuth.maxSeconds) }
    }
}

/// The JSON of an answer, or nil when it is none. Nil too when it is nested deeper than 64 levels, which no answer of the
/// API is: `JSONSerialization` recurses once for each level with no limit of its own, and on Apple platforms a Swift task
/// has a stack of 512 KB, which some 400 nested objects use up, so a foreign body would end the process. A NUL byte is in
/// no UTF-8 JSON, and the encodings that have one could hide brackets from the count.
func foreignJSON(_ data: Data) -> Any? {
    var depth = 0
    var inString = false
    var escaped = false

    for byte in data {
        if byte == 0 { return nil }

        if inString {
            inString = escaped || byte != UInt8(ascii: "\"")
            escaped = !escaped && byte == UInt8(ascii: "\\")
        } else if byte == UInt8(ascii: "\"") {
            inString = true
        } else if byte == UInt8(ascii: "[") || byte == UInt8(ascii: "{") {
            depth += 1

            if depth > 64 { return nil }
        } else if byte == UInt8(ascii: "]") || byte == UInt8(ascii: "}") {
            depth -= 1
        }
    }

    return try? JSONSerialization.jsonObject(with: data)
}
