import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// The version of this SDK, sent in the User-Agent.
let tradersPostSDKVersion = "0.1.0"

extension TradersPostClient {
    /// The API the client talks to unless `baseURL` says otherwise.
    public static let defaultBaseURL = URL(string: "https://api.traderspost.io")!

    /// The environment variable the client reads the token from when none is passed.
    public static let tokenEnvironmentVariable = "TRADERSPOST_TOKEN"

    /// The environment variable that points the client at another API (a local or staging server) when no `baseURL` is passed.
    public static let baseURLEnvironmentVariable = "TRADERSPOST_BASE_URL"
}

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
    private let again: @Sendable ((@Sendable (ResponseInfo) -> Void)?) -> ClientConfiguration

    init(baseURL: String, token: String, userAgent: String, timeout: TimeInterval, box: SessionBox, observer: (@Sendable (ResponseInfo) -> Void)?) {
        self.box = box
        self.timeout = timeout
        self.again = { extra in
            let both: @Sendable (ResponseInfo) -> Void = { info in
                observer?(info)
                extra?(info)
            }

            return ClientConfiguration(baseURL: baseURL, token: token, userAgent: userAgent, timeout: timeout, box: box, observer: both)
        }

        // The same body must be the same bytes, or a retry under the same Idempotency-Key is refused as a different request.
        let helper = CodableHelper()
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        encoder.dateEncodingStrategy = .formatted(helper.dateFormatter)
        helper.jsonEncoder = encoder

        super.init(
            basePath: baseURL,
            customHeaders: ["Authorization": "Bearer \(token)", "User-Agent": userAgent, "Accept": "application/json"],
            requestBuilderFactory: TradersPostRequestBuilderFactory(),
            apiResponseQueue: DispatchQueue(label: "io.traderspost.responses"),
            codableHelper: helper,
            interceptor: ObserverInterceptor(observer)
        )
    }

    /// The same configuration that also tells `extra` of each answer: one `withResponse` call has its own.
    func also(_ extra: @escaping @Sendable (ResponseInfo) -> Void) -> ClientConfiguration {
        again(extra)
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

    /// The timeout, and every id in lower case: `UUID.uuidString` is upper case in Swift and the API's ids are lower case. Ids are
    /// lowered in the path, in the query, and where a JSON string is nothing but an id.
    static func prepare(_ request: URLRequest, with configuration: ClientConfiguration?) -> URLRequest {
        var request = request

        if let configuration {
            request.timeoutInterval = configuration.timeout
        }

        if let url = request.url, let lowered = URL(string: lower(url.absoluteString)) {
            request.url = lowered
        }

        if let body = request.httpBody, let text = String(data: body, encoding: .utf8) {
            request.httpBody = Data(lowerStrings(text).utf8)
        }

        return request
    }

    static func lower(_ text: String) -> String {
        replace(text, in: text.startIndex..<text.endIndex) { $0.lowercased() }
    }

    /// Lowers a UUID only where it is the whole of a JSON string.
    static func lowerStrings(_ text: String) -> String {
        let pattern = try! NSRegularExpression(pattern: "\"([0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12})\"")
        var result = text

        for match in pattern.matches(in: text, range: NSRange(text.startIndex..., in: text)).reversed() {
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
    /// The response is the last answer, so for a call that was retried the one that ended it.
    ///
    ///     let (order, response) = try await client.withResponse { try await client.orders.create(id: id, body: body) }
    ///     print(response.requestId, response.idempotentReplayed)
    public func withResponse<T: Sendable>(_ call: () async throws -> T) async throws -> (value: T, response: ResponseInfo) {
        let capture = CallCapture()
        let value = try await CallCapture.$current.withValue(capture) { try await call() }

        guard let response = capture.last else {
            throw TradersPostError(kind: .invalidRequest, message: "withResponse: the call made no request of this client.")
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
/// that succeeded. A call that is retried reports each attempt.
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

/// Runs the calls of the generated code for a client: turns what they throw into `TradersPostError` and retries what is safe to
/// retry, `maxRetries` times, with the same request (so the same `Idempotency-Key`). A write is retried only when that cannot do it
/// twice (`TradersPostError.isSafeToRetryWrite`); a read, on any 429, 502, 503, 504 or connection failure.
final class Transport: Sendable {
    private let base: ClientConfiguration
    let maxRetries: Int

    /// The configuration of a call: when it runs inside `withResponse`, one that also reports its answers there.
    var configuration: ClientConfiguration {
        guard let capture = CallCapture.current else { return base }

        return base.also { capture.record($0) }
    }

    init(token: String?, baseURL: URL?, timeout: TimeInterval, maxRetries: Int, session: URLSession?, userAgentSuffix: String?, trustedCertificates: TrustedCertificates? = nil, observer: (@Sendable (ResponseInfo) -> Void)?) throws {
        if trustedCertificates != nil {
            guard session == nil else {
                throw TradersPostError.configuration("trustedCertificates cannot be used with session: a session is yours to configure. Give it the delegate of TrustedCertificates.sessionDelegate() instead.")
            }

            guard TrustedCertificates.isSupportedByURLSession else {
                throw TradersPostError.configuration("trustedCertificates is not supported for requests on this platform: Foundation on Linux cannot add a trust anchor to a URLSession. Add the certificate to the system store (update-ca-certificates). A stream can take it: NIOStreamTransport(trustedCertificates:).")
            }
        }

        let given = token ?? ProcessInfo.processInfo.environment[TradersPostClient.tokenEnvironmentVariable]

        guard let secret = given?.trimmingCharacters(in: .whitespacesAndNewlines), !secret.isEmpty else {
            throw TradersPostError.configuration(
                "No API token: pass `token:` or set the \(TradersPostClient.tokenEnvironmentVariable) environment variable."
            )
        }

        guard maxRetries >= 0 else {
            throw TradersPostError.configuration("maxRetries must be 0 or more.")
        }

        guard timeout > 0 else {
            throw TradersPostError.configuration("timeout must be more than 0 seconds.")
        }

        var base = try Transport.resolve(baseURL).absoluteString

        while base.hasSuffix("/") {
            base.removeLast()
        }

        var userAgent = "traderspost-swift/\(tradersPostSDKVersion)"

        if let suffix = userAgentSuffix?.trimmingCharacters(in: .whitespaces), !suffix.isEmpty {
            userAgent += " " + suffix
        }

        self.maxRetries = maxRetries
        self.base = ClientConfiguration(baseURL: base, token: secret, userAgent: userAgent, timeout: timeout, box: SessionBox(session, trustedCertificates: trustedCertificates), observer: observer)
    }

    /// The API to talk to: the one passed, else `TRADERSPOST_BASE_URL`, else production.
    private static func resolve(_ baseURL: URL?) throws -> URL {
        if let baseURL {
            return baseURL
        }

        guard let text = ProcessInfo.processInfo.environment[TradersPostClient.baseURLEnvironmentVariable], !text.isEmpty else {
            return TradersPostClient.defaultBaseURL
        }

        guard let url = URL(string: text), url.scheme != nil, url.host != nil else {
            throw TradersPostError.configuration("\(TradersPostClient.baseURLEnvironmentVariable) is not a URL.")
        }

        return url
    }

    /// A random key for a write that the caller gave none: the same key is used for every attempt of the call.
    static func newIdempotencyKey() -> String {
        UUID().uuidString.lowercased()
    }

    /// Whether `failure` may be answered with the same request again. What reaches a broker (an order, its change, closing a position,
    /// and the dry runs of them) is held to the strictest rule, a write to the next, anything else is a read.
    private static func mayRetry(_ failure: TradersPostError, write: Bool, brokerOrder: Bool) -> Bool {
        if brokerOrder {
            return failure.isSafeToRetryBrokerOrder
        }

        return write ? failure.isSafeToRetryWrite : failure.isRetryable
    }

    /// Runs `call`, and again after a pause when it failed in a way that is safe to repeat.
    func send<T: Sendable>(write: Bool = false, brokerOrder: Bool = false, _ call: () async throws -> T) async throws -> T {
        var attempt = 0

        while true {
            do {
                return try await call()
            } catch let response as ErrorResponse {
                let failure = TradersPostError(response)

                if (failure.underlying as? URLError)?.code == .cancelled || Task.isCancelled {
                    throw CancellationError()
                }

                guard attempt < maxRetries, Transport.mayRetry(failure, write: write, brokerOrder: brokerOrder) else {
                    throw failure
                }

                try await Task.sleep(nanoseconds: UInt64(Transport.delay(retryAfter: failure.retryAfter, attempt: attempt) * 1_000_000_000))
                attempt += 1
            }
        }
    }

    /// Seconds to wait: `Retry-After` (at most 30), else an exponential backoff with jitter.
    static func delay(retryAfter: TimeInterval?, attempt: Int) -> TimeInterval {
        if let retryAfter {
            return min(retryAfter, 30)
        }

        return min(0.5 * pow(2, Double(attempt)), 8) * Double.random(in: 0.5...1.0)
    }
}
