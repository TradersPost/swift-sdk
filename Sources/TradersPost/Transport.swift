import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// The version of this SDK, sent in the User-Agent.
let tradersPostSDKVersion = "0.5.0"

extension TradersPostClient {
    /// The API the client talks to unless `baseURL` says otherwise.
    public static let defaultBaseURL = URL(string: "https://api.traderspost.io")!

    /// The environment variable the client reads the token from when none is passed.
    public static let tokenEnvironmentVariable = "TRADERSPOST_TOKEN"
}

/// What answers the access token to send now: of an OAuth ``TokenSet`` your app keeps and refreshes, for example. The client calls it
/// before every request and before every streaming session it creates, keeps no value and refreshes nothing.
public typealias TokenProvider = @Sendable () async throws -> String

extension URLSessionConfiguration {
    /// For a session the SDK makes: the system's settings (proxy, TLS, timeouts), with nothing kept from one call to the next. No
    /// cache, so no answer of an earlier call, a redirect from something in between included, is served again, and no cookies.
    static var keepingNothing: URLSessionConfiguration {
        let configuration = URLSessionConfiguration.default
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false

        return configuration
    }
}

/// The `URLSession` of a client: its own, which it invalidates when the client is released, or one the caller passed in.
final class SessionBox: Sendable {
    let session: URLSession
    /// False for a session the caller passed in.
    let owned: Bool
    private let trust: TrustedCertificates?

    init(_ session: URLSession?, trustedCertificates: TrustedCertificates? = nil) {
        self.owned = session == nil
        self.trust = trustedCertificates
        self.session = session ?? URLSession(configuration: .keepingNothing, delegate: ClientSessionDelegate(trustedCertificates), delegateQueue: nil)
    }

    /// What a request is sent with: the client's own session refuses redirects itself.
    var sender: any URLSessionProtocol {
        DeadlinedSession(inner: plainSender)
    }

    private var plainSender: any URLSessionProtocol {
        #if canImport(FoundationNetworking)
        // A session of the caller is used as it is: the delegate of a task is not the SDK's to set there.
        return owned ? OneSendSession(session: session) : session
        #else
        return owned ? WatchedSession(session: session) : RedirectRefusingSession(session: session)
        #endif
    }

    /// What a streaming session is asked for with: the client's own session, reading no more of the answer than a session can be.
    /// A session of the caller is used as it is.
    var streamSessionSender: any URLSessionProtocol {
        owned ? DeadlinedSession(inner: CappedSession(trust: trust, limit: 1 << 20)) : sender
    }

    deinit {
        if owned {
            session.finishTasksAndInvalidate()
        }
    }
}

/// What every request of one client shares: the generated configuration, with the session and the timeout.
final class ClientConfiguration: TradersPostAPIConfiguration, @unchecked Sendable {
    let box: SessionBox
    let timeout: TimeInterval
    private let again: @Sendable (TimeInterval?, [String: String], (@Sendable (ResponseInfo) -> Void)?) -> ClientConfiguration

    init(baseURL: String, token: String?, userAgent: String, timeout: TimeInterval, box: SessionBox, observer: (@Sendable (ResponseInfo) -> Void)?, codableHelper: CodableHelper? = nil) {
        self.box = box
        self.timeout = timeout

        // A call with its own options is a configuration of its own that shares this one's codec: a codec of its own would build its
        // date formatter and decoder again on every call.
        let helper = codableHelper ?? Self.codec()

        self.again = { own, headers, extra in
            let both: @Sendable (ResponseInfo) -> Void = { info in
                observer?(info)
                extra?(info)
            }

            let configuration = ClientConfiguration(baseURL: baseURL, token: token, userAgent: userAgent, timeout: own ?? timeout, box: box, observer: both, codableHelper: helper)

            for (name, value) in headers {
                configuration.customHeaders[name] = value
            }

            return configuration
        }

        // Foundation leaves a body as it came when `Content-Encoding` is a list (`identity, gzip`): no compression is asked for.
        var headers = ["User-Agent": userAgent, "Accept": "application/json", "Accept-Encoding": "identity"]
        // With a token provider each call brings its own `Authorization`.
        headers["Authorization"] = token.map { "Bearer \($0)" }

        super.init(
            basePath: baseURL,
            customHeaders: headers,
            requestBuilderFactory: TradersPostRequestBuilderFactory(),
            apiResponseQueue: DispatchQueue(label: "io.traderspost.responses"),
            codableHelper: helper,
            interceptor: ObserverInterceptor(observer)
        )
    }

    /// The encoder writes the same body as the same bytes, or a repeat by the caller under the same Idempotency-Key is refused as a
    /// different request; the decoder reads timestamps without a date formatter.
    private static func codec() -> CodableHelper {
        let helper = CodableHelper()
        let formatter = helper.dateFormatter

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        encoder.dateEncodingStrategy = .formatted(formatter)
        helper.jsonEncoder = encoder

        let decoder = JSONDecoder.reading(timestampsAs: formatter)
        helper.jsonDecoder = decoder

        return helper
    }

    /// The same configuration for one call: its own timeout and extra headers, and `extra` told of each answer.
    func derived(timeout: TimeInterval?, headers: [String: String], extra: (@Sendable (ResponseInfo) -> Void)?) -> ClientConfiguration {
        again(timeout, headers, extra)
    }
}

final class TradersPostRequestBuilderFactory: RequestBuilderFactory, Sendable {
    func getNonDecodableBuilder<T>() -> RequestBuilder<T>.Type {
        TradersPostVoidRequestBuilder<T>.self
    }

    func getBuilder<T: Decodable>() -> RequestBuilder<T>.Type {
        TradersPostRequestBuilder<T>.self
    }
}

/// Sends with the session and the timeout of the client instead of the generated shared session.
final class TradersPostRequestBuilder<T: Decodable & Sendable>: URLSessionDecodableRequestBuilder<T>, @unchecked Sendable {
    override func createURLSession() -> URLSessionProtocol {
        let box = (apiConfiguration as? ClientConfiguration)?.box

        // A stream asks for a session again by itself, for as long as it runs: its answer is not read without a limit.
        if URLString.hasSuffix("/v1/streaming/sessions"), let box {
            return box.streamSessionSender
        }

        return box?.sender ?? super.createURLSession()
    }

    /// A rotation that answers an empty URL decodes like any other: it is failed here, where the bytes of the answer still are.
    override func execute(completion: @Sendable @escaping (_ result: Swift.Result<Response<T>, ErrorResponse>) -> Void) -> RequestTask {
        guard URLString.hasSuffix("/rotate-webhook"), let url = URL(string: URLString) else { return super.execute(completion: completion) }

        return super.execute { result in
            guard case let .success(answer) = result, TradersPostError.rotationWithoutURL(answer.bodyData) != nil else {
                return completion(result)
            }

            let response = HTTPURLResponse(url: url, statusCode: answer.statusCode, httpVersion: nil, headerFields: answer.header)

            completion(.failure(ErrorResponse.error(answer.statusCode, answer.bodyData, response, DecodableRequestBuilderError.emptyDataResponse)))
        }
    }

    override func createURLRequest(urlSession: URLSessionProtocol, method: HTTPMethod, encoding: ParameterEncoding, headers: [String: String]) throws -> URLRequest {
        let request = try super.createURLRequest(urlSession: urlSession, method: method, encoding: encoding, headers: headers)

        return Wire.prepare(request, with: apiConfiguration as? ClientConfiguration)
    }
}

final class TradersPostVoidRequestBuilder<T: Sendable>: URLSessionRequestBuilder<T>, @unchecked Sendable {
    override func createURLSession() -> URLSessionProtocol {
        (apiConfiguration as? ClientConfiguration)?.box.sender ?? super.createURLSession()
    }

    override func createURLRequest(urlSession: URLSessionProtocol, method: HTTPMethod, encoding: ParameterEncoding, headers: [String: String]) throws -> URLRequest {
        let request = try super.createURLRequest(urlSession: urlSession, method: method, encoding: encoding, headers: headers)

        return Wire.prepare(request, with: apiConfiguration as? ClientConfiguration)
    }
}

/// What leaves the client, made right for the API.
enum Wire {
    private static let uuid = try! NSRegularExpression(pattern: "[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12}")

    private static let quotedUUID = try! NSRegularExpression(pattern: "\"([0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12})\"")

    /// The longest a request is given, a day: a longer `timeout` is this.
    static let longestTimeout: TimeInterval = 86_400

    /// The timeout, and every id in lower case: `UUID.uuidString` is upper case in Swift and the API's ids are lower case. Ids are
    /// lowered in the path, in the query, and where a JSON string is nothing but an id.
    static func prepare(_ request: URLRequest, with configuration: ClientConfiguration?) -> URLRequest {
        var request = request

        if let configuration {
            // Foundation counts a timeout in milliseconds in an integer: a huge one would overflow.
            let timeout = min(configuration.timeout, Self.longestTimeout)

            #if canImport(FoundationNetworking)
            // Foundation on Linux cuts the timeout to whole seconds: 0.5 would become 0 and every call would time out at once.
            request.timeoutInterval = max(1, timeout.rounded(.up))
            #else
            request.timeoutInterval = timeout
            #endif
        }

        if let url = request.url, let lowered = URL(string: lower(url.absoluteString)) {
            request.url = lowered
        }

        if let body = request.httpBody, let text = String(data: body, encoding: .utf8) {
            let lowered = lowerStrings(text)

            if lowered != text {
                request.httpBody = Data(lowered.utf8)
            }
        }

        #if canImport(FoundationNetworking)
        // libcurl, which Foundation on Linux sends with, sends a request again by itself when a reused connection dies before the
        // answer, and the client never repeats a write. It cannot send a body it has used up again, so a write that has none (a
        // cancel, a close) is given an empty object, which the API reads as no body. The client's own session ends such a call at once
        // (`OneSendSession`).
        if !["GET", "HEAD"].contains(request.httpMethod ?? "GET"), request.httpBody?.isEmpty ?? true {
            request.httpBody = Data("{}".utf8)
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        #endif

        return request
    }

    static func lower(_ text: String) -> String {
        replace(text, in: text.startIndex..<text.endIndex) { $0.lowercased() }
    }

    /// Lowers a UUID only where it is the whole of a JSON string.
    static func lowerStrings(_ text: String) -> String {
        var result = text

        for match in quotedUUID.matches(in: text, range: NSRange(text.startIndex..., in: text)).reversed() {
            if let range = Range(match.range, in: result) {
                result.replaceSubrange(range, with: result[range].lowercased())
            }
        }

        return result
    }

    private static func replace(_ text: String, in range: Range<String.Index>, _ transform: (String) -> String) -> String {
        var result = text

        for match in uuid.matches(in: text, range: NSRange(range, in: text)).reversed() {
            if let found = Range(match.range, in: result) {
                result.replaceSubrange(found, with: transform(String(result[found])))
            }
        }

        return result
    }
}

/// Collects the answers of the calls made inside one `withResponse`.
final class CallCapture: @unchecked Sendable {
    @TaskLocal static var current: CallCapture?

    private let lock = NSLock()
    private var infos: [ResponseInfo] = []

    func record(_ info: ResponseInfo) {
        lock.lock()
        infos.append(info)
        lock.unlock()
    }

    var last: ResponseInfo? {
        lock.lock()
        defer { lock.unlock() }

        return infos.last
    }
}

extension TradersPostClient {
    /// Runs one call and answers its value with what the API answered: the status, the headers, `requestId`, `idempotentReplayed`.
        ///
    ///     let (order, response) = try await client.withResponse { try await client.orders.create(id: id, body: body) }
    ///     print(response.requestId, response.idempotentReplayed)
    public func withResponse<T: Sendable>(_ call: () async throws -> T) async throws -> (value: T, response: ResponseInfo) {
        let capture = CallCapture()
        let value = try await CallCapture.$current.withValue(capture) { try await call() }

        guard let response = capture.last else {
            throw TradersPostError(kind: .invalidArgument, message: "withResponse: the call made no request of this client.")
        }

        return (value, response)
    }
}

/// Tells the observer of a client about each answer the API gives.
final class ObserverInterceptor: OpenAPIInterceptor, Sendable {
    private let observer: (@Sendable (ResponseInfo) -> Void)?

    init(_ observer: (@Sendable (ResponseInfo) -> Void)?) {
        self.observer = observer
    }

    func intercept<T>(urlRequest: URLRequest, urlSession: URLSessionProtocol, requestBuilder: RequestBuilder<T>, completion: @Sendable @escaping (Result<URLRequest, Error>) -> Void) {
        completion(.success(urlRequest))
    }

    func retry<T>(urlRequest: URLRequest, urlSession: URLSessionProtocol, requestBuilder: RequestBuilder<T>, data: Data?, response: URLResponse?, error: Error, completion: @Sendable @escaping (OpenAPIInterceptorRetry) -> Void) {
        completion(.dontRetry)
    }

    func willSendRequest<T>(urlRequest: URLRequest, urlSession: URLSessionProtocol, requestBuilder: RequestBuilder<T>) {}

    func didReceiveResponse<T>(urlRequest: URLRequest, urlSession: URLSessionProtocol, requestBuilder: RequestBuilder<T>, data: Data?, response: URLResponse?, error: Error?) {
        if let observer, let http = response as? HTTPURLResponse {
            observer(ResponseInfo(request: urlRequest, response: http))
        }
    }

    func didComplete<T>(urlRequest: URLRequest, urlSession: URLSessionProtocol, requestBuilder: RequestBuilder<T>, data: Data?, response: URLResponse?, result: Result<T, Error>) {}
}

/// What the API answered to one request, success or not: for logging, and to see `Idempotent-Replayed` and the request id of a call
/// that succeeded.
public struct ResponseInfo: Sendable {
    public let method: String
    public let path: String
    public let status: Int
    /// The headers of the answer, with lowercased names.
    public let headers: [String: String]

    init(request: URLRequest, response: HTTPURLResponse) {
        self.method = request.httpMethod ?? "GET"
        self.path = request.url?.path ?? ""
        self.status = response.statusCode

        var headers: [String: String] = [:]
        for (name, value) in response.allHeaderFields {
            headers[String(describing: name).lowercased()] = String(describing: value)
        }
        self.headers = headers
    }

    /// The `X-Request-Id` of the answer: quote it to TradersPost support.
    public var requestId: String? { headers["x-request-id"] }

    /// True when the API answered a repeated idempotency key with the result of the first call instead of doing it again.
    public var idempotentReplayed: Bool { headers["idempotent-replayed"]?.lowercased() == "true" }
}

/// Runs the calls of the generated code for a client and turns what they throw into `TradersPostError`. It never retries: a call is
/// sent once, and what the caller needs to decide (`retryAfter`, the headers, the body, the idempotency key sent, the advisory
/// `retryable`) is on the error.
final class Transport: Sendable, CustomReflectable {
    private let base: ClientConfiguration
    private let tokenProvider: TokenProvider?

    /// `dump` of a client shows nothing of what it sends: the token is in there.
    var customMirror: Mirror { Mirror(self, children: [:], displayStyle: .class) }

    /// The configuration of a call: when it runs inside `withResponse`, one that also reports its answers there.
    var configuration: ClientConfiguration {
        let capture = CallCapture.current
        let scope = CallScope.current

        guard capture != nil || scope != nil else { return base }

        return base.derived(timeout: scope?.timeout, headers: scope?.headers ?? [:]) { info in
            capture?.record(info)
            scope?.onResponse?(info)
        }
    }

    init(token: String?, tokenProvider: TokenProvider? = nil, baseURL: URL?, timeout: TimeInterval, session: URLSession?, userAgentSuffix: String?, trustedCertificates: TrustedCertificates? = nil, observer: (@Sendable (ResponseInfo) -> Void)?) throws {
        if trustedCertificates != nil {
            guard session == nil else {
                throw TradersPostError.configuration("trustedCertificates cannot be used with session: a session is yours to configure. Give it the delegate of TrustedCertificates.sessionDelegate() instead.")
            }

            guard TrustedCertificates.isSupportedByURLSession else {
                throw TradersPostError.configuration("trustedCertificates is not supported for requests on this platform: Foundation on Linux cannot add a trust anchor to a URLSession. Add the certificate to the system store (update-ca-certificates). A stream can take it: NIOStreamTransport(trustedCertificates:).")
            }
        }

        var secret: String?

        if tokenProvider != nil {
            guard token == nil else {
                throw TradersPostError.configuration("Pass either `token:` or `tokenProvider:`, not both.")
            }
        } else {
            let given = token ?? ProcessInfo.processInfo.environment[TradersPostClient.tokenEnvironmentVariable]
            secret = given?.trimmingCharacters(in: .whitespacesAndNewlines)

            if let secret, !RequestOptions.isHeaderValue(secret) {
                throw TradersPostError.configuration("The API token holds a character that is not printable ASCII, so it cannot be sent.")
            }

            guard let secret, !secret.isEmpty else {
                throw TradersPostError.configuration(
                    "No API token: pass `token:` or `tokenProvider:`, or set the \(TradersPostClient.tokenEnvironmentVariable) environment variable."
                )
            }
        }

        self.tokenProvider = tokenProvider

        guard timeout > 0, timeout.isFinite else {
            throw TradersPostError.configuration("timeout must be more than 0 seconds and finite.")
        }

        let address = Transport.resolve(baseURL)

        // Credentials in the address would be printed with it, by the errors of a call among others, and the API takes none.
        guard ["http", "https"].contains(address.scheme?.lowercased() ?? ""), address.host?.isEmpty == false, address.user == nil, address.password == nil, address.query == nil, address.fragment == nil else {
            throw TradersPostError.configuration("baseURL must be an http or https address with a host and without credentials, a query or a fragment.")
        }

        var base = address.absoluteString

        while base.hasSuffix("/") {
            base.removeLast()
        }

        var userAgent = "traderspost-swift/\(tradersPostSDKVersion)"

        if let suffix = userAgentSuffix?.trimmingCharacters(in: .whitespaces), !suffix.isEmpty {
            userAgent += " " + suffix
        }

        guard RequestOptions.isHeaderValue(userAgent) else {
            throw TradersPostError.configuration("userAgentSuffix holds a character that is not printable ASCII.")
        }

        self.base = ClientConfiguration(baseURL: base, token: secret, userAgent: userAgent, timeout: timeout, box: SessionBox(session, trustedCertificates: trustedCertificates), observer: observer)
    }

    /// The API to talk to: the one passed, else production. The environment is never consulted: only the token is read from it.
    private static func resolve(_ baseURL: URL?) -> URL {
        baseURL ?? TradersPostClient.defaultBaseURL
    }

    /// A random key for a write that the caller gave none. It is on the error of a failed write (`idempotencyKey`), so the caller can
    /// repeat the call with it.
    static func newIdempotencyKey() -> String {
        UUID().uuidString.lowercased()
    }

    /// The key a write is sent with: the argument, else the one of the options, else a random one.
    static func key(_ given: String?, _ options: RequestOptions?) throws -> String {
        try options?.validate(write: true)

        // An empty key is none: sent empty, or left out by a proxy, a repeat could not be told from a new write.
        guard let key = [given, options?.idempotencyKey].lazy.compactMap({ $0 }).first(where: { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) else {
            return newIdempotencyKey()
        }

        // Refused, not changed: a key that is dropped or rewritten on the way would not tell a repeat from a new write.
        guard key.unicodeScalars.allSatisfy({ (" "..."~").contains($0) }) else {
            throw TradersPostError(kind: .invalidArgument, message: "The idempotency key must be visible ASCII text and spaces: nothing was sent.")
        }

        return key
    }

    /// Refuses an id that would name another route once it is in the path (an empty one, `.`, `..`): nothing is sent. A `/` in an id
    /// is percent-encoded by the generated request.
    static func pathID(_ value: String, _ name: String) throws {
        if value.isEmpty || value == "." || value == ".." {
            throw TradersPostError(kind: .invalidArgument, message: "\(name) must not be empty, \".\" or \"..\".")
        }
    }

    /// The token of the provider, or an error that says nothing was sent. It never holds the token.
    private static func token(from provider: @escaping TokenProvider, within seconds: TimeInterval, idempotencyKey: String?) async throws -> String {
        let given: String
        let expired = Latch()
        let timer = Task {
            try await Task.sleep(nanoseconds: UInt64(seconds * 1e9))
            expired.raise()
        }
        defer { timer.cancel() }

        do {
            // The provider is not waited for: one that ignores cancellation would keep the call past its deadline.
            guard let answer = try await race(provider, stop: expired) else {
                try Task.checkCancellation()

                throw TradersPostError.tokenProviderTimedOut(after: seconds, idempotencyKey: idempotencyKey)
            }

            given = answer
        } catch let timedOut as TradersPostError where timedOut.kind == .timeout && timedOut.fromTokenProvider {
            throw timedOut
        } catch let cancelled as CancellationError where Task.isCancelled {
            // Only when the call itself was cancelled: a provider's own is its failure.
            throw cancelled
        } catch {
            throw TradersPostError.tokenProvider("The token provider failed, so nothing was sent.", underlying: error)
        }

        let token = given.trimmingCharacters(in: .whitespacesAndNewlines)

        guard !token.isEmpty, RequestOptions.isHeaderValue(token) else {
            throw TradersPostError.tokenProvider("The token provider answered no usable token, so nothing was sent.")
        }

        return token
    }

    /// Runs `call` once. `write` is a call that changes something (it was sent with `idempotencyKey`), `brokerOrder` one that reaches a
    /// broker; they only decide the advice `retryable` of the error it throws.
    func send<T: Sendable>(options: RequestOptions? = nil, write: Bool = false, brokerOrder: Bool = false, idempotencyKey: String? = nil, _ call: () async throws -> T) async throws -> T {
        do {
            try options?.validate(write: write)

            var scope = options.map { CallScope(timeout: $0.timeout, headers: $0.headers, onResponse: $0.onResponse) }

            if let tokenProvider {
                try Task.checkCancellation()
                // One deadline for the whole call: what the provider takes comes out of the request's time.
                let allowed = min(options?.timeout ?? base.timeout, Wire.longestTimeout)
                let started = DispatchTime.now().uptimeNanoseconds
                let token = try await Transport.token(from: tokenProvider, within: allowed, idempotencyKey: write ? idempotencyKey : nil)
                let left = allowed - Double(DispatchTime.now().uptimeNanoseconds - started) / 1e9
                var authorized = scope ?? CallScope(timeout: nil, headers: [:], onResponse: nil)
                authorized.timeout = max(left, 0.001)
                authorized.headers["Authorization"] = "Bearer \(token)"
                scope = authorized
            }

            // Cancelled before anything was sent: nothing happened, so it is the plain cancellation.
            try Task.checkCancellation()

            let prepared = scope

            return try await CallScope.$current.withValue(prepared) { try await call() }
        } catch let response as ErrorResponse {
            let failure = TradersPostError(response, write: write, brokerOrder: brokerOrder, idempotencyKey: idempotencyKey, callerSession: !base.box.owned)

            let cancelled = (failure.underlying as? URLError)?.code == .cancelled || failure.underlying is CancellationError || Task.isCancelled

            guard cancelled else { throw failure }

            guard write else { throw CancellationError() }

            // A write the API answered with an error is settled: the answer says more than the cancellation.
            if let status = failure.status, !(200..<300).contains(status) {
                throw failure
            }

            throw TradersPostError.cancelledWrite(status: failure.status, idempotencyKey: idempotencyKey)
        }
    }
}
