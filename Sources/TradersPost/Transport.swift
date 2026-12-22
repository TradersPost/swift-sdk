import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// The version of this SDK, sent in the User-Agent.
let tradersPostSDKVersion = "0.4.0"

extension TradersPostClient {
    /// The API the client talks to unless `baseURL` says otherwise.
    public static let defaultBaseURL = URL(string: "https://api.traderspost.io")!

    /// The environment variable the client reads the token from when none is passed.
    public static let tokenEnvironmentVariable = "TRADERSPOST_TOKEN"
}

/// What answers the access token to send now: of an OAuth ``TokenSet`` your app keeps and refreshes, for example. The client calls it
/// before every request and before every streaming session it creates, keeps no value and refreshes nothing.
public typealias TokenProvider = @Sendable () async throws -> String

/// The `URLSession` of a client: its own, which it invalidates when the client is released, or one the caller passed in.
final class SessionBox: Sendable {
    let session: URLSession
    private let owned: Bool

    init(_ session: URLSession?, trustedCertificates: TrustedCertificates? = nil) {
        self.owned = session == nil

        #if canImport(Security)
        if let session {
            self.session = session
        } else if let trustedCertificates {
            self.session = URLSession(configuration: .default, delegate: TrustedCertificatesDelegate(trustedCertificates), delegateQueue: nil)
        } else {
            self.session = URLSession(configuration: .default)
        }
        #else
        self.session = session ?? URLSession(configuration: .default)
        #endif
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

        var headers = ["User-Agent": userAgent, "Accept": "application/json"]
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
        (apiConfiguration as? ClientConfiguration)?.box.session ?? super.createURLSession()
    }

    override func createURLRequest(urlSession: URLSessionProtocol, method: HTTPMethod, encoding: ParameterEncoding, headers: [String: String]) throws -> URLRequest {
        let request = try super.createURLRequest(urlSession: urlSession, method: method, encoding: encoding, headers: headers)

        return Wire.prepare(request, with: apiConfiguration as? ClientConfiguration)
    }
}

final class TradersPostVoidRequestBuilder<T: Sendable>: URLSessionRequestBuilder<T>, @unchecked Sendable {
    override func createURLSession() -> URLSessionProtocol {
        (apiConfiguration as? ClientConfiguration)?.box.session ?? super.createURLSession()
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

    /// The timeout, and every id in lower case: `UUID.uuidString` is upper case in Swift and the API's ids are lower case. Ids are
    /// lowered in the path, in the query, and where a JSON string is nothing but an id.
    static func prepare(_ request: URLRequest, with configuration: ClientConfiguration?) -> URLRequest {
        var request = request

        if let configuration {
            #if canImport(FoundationNetworking)
            // Foundation on Linux cuts the timeout to whole seconds: 0.5 would become 0 and every call would time out at once.
            request.timeoutInterval = max(1, configuration.timeout.rounded(.up))
            #else
            request.timeoutInterval = configuration.timeout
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
        // cancel, a close) is given an empty object, which the API reads as no body.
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

            guard let secret, !secret.isEmpty else {
                throw TradersPostError.configuration(
                    "No API token: pass `token:` or `tokenProvider:`, or set the \(TradersPostClient.tokenEnvironmentVariable) environment variable."
                )
            }
        }

        self.tokenProvider = tokenProvider

        guard timeout > 0 else {
            throw TradersPostError.configuration("timeout must be more than 0 seconds.")
        }

        var base = Transport.resolve(baseURL).absoluteString

        while base.hasSuffix("/") {
            base.removeLast()
        }

        var userAgent = "traderspost-swift/\(tradersPostSDKVersion)"

        if let suffix = userAgentSuffix?.trimmingCharacters(in: .whitespaces), !suffix.isEmpty {
            userAgent += " " + suffix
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

        return given ?? options?.idempotencyKey ?? newIdempotencyKey()
    }

    /// The token of the provider, or an error that says nothing was sent. It never holds the token.
    private static func token(from provider: TokenProvider) async throws -> String {
        let given: String

        do {
            given = try await provider()
        } catch let cancelled as CancellationError {
            throw cancelled
        } catch {
            throw TradersPostError.tokenProvider("The token provider failed, so nothing was sent.", underlying: error)
        }

        let token = given.trimmingCharacters(in: .whitespacesAndNewlines)

        guard !token.isEmpty, !token.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else {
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
                let token = try await Transport.token(from: tokenProvider)
                var authorized = scope ?? CallScope(timeout: nil, headers: [:], onResponse: nil)
                authorized.headers["Authorization"] = "Bearer \(token)"
                scope = authorized
            }

            // Cancelled before anything was sent: nothing happened, so it is the plain cancellation.
            try Task.checkCancellation()

            let prepared = scope

            return try await CallScope.$current.withValue(prepared) { try await call() }
        } catch let response as ErrorResponse {
            let failure = TradersPostError(response, write: write, brokerOrder: brokerOrder, idempotencyKey: idempotencyKey)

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
