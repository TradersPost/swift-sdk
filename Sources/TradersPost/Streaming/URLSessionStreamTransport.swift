#if canImport(Darwin)
import Foundation

/// The WebSocket transport of the Apple platforms: `URLSessionWebSocketTask`, with the system's TLS, proxies and certificates. It is
/// the default there. (On Linux the same class of Foundation is built on libcurl and does not work against the API: the
/// default there is `NIOStreamTransport`.)
public struct URLSessionStreamTransport: StreamTransport {
    private let configuration: URLSessionConfiguration
    private let trustedCertificates: TrustedCertificates?

    /// - Parameters:
    ///   - configuration: The configuration of the session that carries the sockets (a proxy, a timeout), used as it is. Left out, the
    ///     system's settings with no cache and no cookies.
    ///   - trustedCertificates: Certificate authorities to trust besides the system's, for a server whose certificate the system does
    ///     not know (a private CA, a local API). Added to the system's roots; the host name is still checked.
    public init(configuration: URLSessionConfiguration? = nil, trustedCertificates: TrustedCertificates? = nil) {
        self.configuration = configuration ?? .keepingNothing
        self.trustedCertificates = trustedCertificates
    }

    public func connect(_ request: StreamConnectRequest) async throws -> any StreamConnection {
        let delegate = SocketDelegate(trustedCertificates: trustedCertificates)
        let session = URLSession(configuration: configuration, delegate: delegate, delegateQueue: nil)
        var urlRequest = URLRequest(url: request.url)

        for (name, value) in request.headers {
            urlRequest.setValue(value, forHTTPHeaderField: name)
        }

        let task = session.webSocketTask(with: urlRequest)
        // A snapshot of a large account is one text frame of up to 1 MiB.
        task.maximumMessageSize = 4 << 20
        task.resume()

        do {
            try await withTaskCancellationHandler {
                try await delegate.opened()
            } onCancel: {
                delegate.abandon(task, of: session)
            }
        } catch is CancellationError {
            // The session is the delegate's to end: see `abandon`.
            throw CancellationError()
        } catch {
            let response = task.response as? HTTPURLResponse
            session.invalidateAndCancel()

            if let response, response.statusCode != 101 {
                let retry = response.value(forHTTPHeaderField: "Retry-After").flatMap(TradersPostError.seconds)

                throw StreamHandshakeFailure(status: response.statusCode, retryAfter: retry, message: HTTPURLResponse.localizedString(forStatusCode: response.statusCode))
            }

            throw error
        }

        return URLSessionStreamConnection(session: session, task: task, delegate: delegate)
    }
}

private final class SocketDelegate: NSObject, URLSessionWebSocketDelegate, URLSessionTaskDelegate, @unchecked Sendable {
    private let trust: TrustedCertificates?
    private let lock = NSLock()
    private var protocolName: String?
    private var openError: (any Error)?
    private var openResult: Bool?
    private var openWaiter: CheckedContinuation<Void, any Error>?
    private var abandoned: (@Sendable () -> Void)?
    private var closeCode: Int?
    private var closeReason: String?
    /// Raised when the server's close frame (and so its code) is known. A connection that just ends never raises it.
    let closed = Latch()

    var negotiated: String? {
        lock.lock()
        defer { lock.unlock() }

        return protocolName
    }

    var close: (code: Int?, reason: String?) {
        lock.lock()
        defer { lock.unlock() }

        return (closeCode, closeReason)
    }

    func opened() async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
            lock.lock()
            if let result = openResult {
                let error = openError
                lock.unlock()

                if result {
                    continuation.resume()
                } else {
                    continuation.resume(throwing: error ?? URLError(.cannotConnectToHost))
                }
            } else {
                openWaiter = continuation
                lock.unlock()
            }
        }
    }

    private func settle(_ success: Bool, error: (any Error)? = nil) {
        lock.lock()
        if openResult != nil {
            lock.unlock()
            return
        }
        openResult = success
        openError = error
        let waiter = openWaiter
        openWaiter = nil
        lock.unlock()

        if success {
            waiter?.resume()
        } else {
            waiter?.resume(throwing: error ?? URLError(.cannotConnectToHost))
        }
    }

    /// Nobody waits for the connection any more. The handshake is not cancelled: a `URLSession` task cancelled while the server's `101`
    /// is on its way can leave the socket open for good. It is closed as soon as it has opened, and cut off if it has not after
    /// a few seconds.
    func abandon(_ task: URLSessionWebSocketTask, of session: URLSession) {
        let close: @Sendable () -> Void = {
            task.cancel(with: .goingAway, reason: nil)
            session.finishTasksAndInvalidate()
        }

        lock.lock()
        let opened = openResult == true
        abandoned = close
        lock.unlock()

        settle(false, error: CancellationError())

        if opened {
            close()
        } else {
            DispatchQueue.global().asyncAfter(deadline: .now() + 5) { session.invalidateAndCancel() }
        }
    }

    init(trustedCertificates: TrustedCertificates?) {
        trust = trustedCertificates
    }

    func urlSession(_ session: URLSession, didReceive challenge: URLAuthenticationChallenge, completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        guard let trust else {
            completionHandler(.performDefaultHandling, nil)
            return
        }

        let (disposition, credential) = trust.disposition(for: challenge)
        completionHandler(disposition, credential)
    }

    // The ticket goes to the address the session named and nowhere else.
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }

    func urlSession(_ session: URLSession, webSocketTask: URLSessionWebSocketTask, didOpenWithProtocol protocol: String?) {
        lock.lock()
        protocolName = `protocol`
        let close = abandoned
        lock.unlock()
        settle(true)
        close?()
    }

    func urlSession(_ session: URLSession, webSocketTask: URLSessionWebSocketTask, didCloseWith closeCode: URLSessionWebSocketTask.CloseCode, reason: Data?) {
        lock.lock()
        self.closeCode = closeCode.rawValue
        closeReason = reason.flatMap { String(data: $0, encoding: .utf8) }
        lock.unlock()
        closed.raise()
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
        lock.lock()
        let wasAbandoned = abandoned != nil
        lock.unlock()

        if wasAbandoned { session.finishTasksAndInvalidate() }

        settle(false, error: error ?? URLError(.networkConnectionLost))
    }
}

private final class URLSessionStreamConnection: StreamConnection, @unchecked Sendable {
    private let session: URLSession
    private let task: URLSessionWebSocketTask
    private let delegate: SocketDelegate
    private let finished = Locked(false)

    init(session: URLSession, task: URLSessionWebSocketTask, delegate: SocketDelegate) {
        self.session = session
        self.task = task
        self.delegate = delegate
    }

    var negotiatedSubprotocol: String? { delegate.negotiated }

    func receive() async throws -> StreamFrame {
        do {
            switch try await task.receive() {
            case let .string(text):
                return .text(text)
            case let .data(data):
                return .binary(data)
            @unknown default:
                return .binary(Data())
            }
        } catch {
            // A close arrives as a failed receive; the close code comes through the delegate a moment later.
            // No task waits on `closed` itself: a connection that dies without a close frame never raises it.
            let done = Latch.after(0.5)
            let registration = delegate.closed.onRaise { done.raise() }
            await done.wait()
            delegate.closed.forget(registration)

            let (code, reason) = delegate.close

            if code != nil {
                return .closed(code: code == 0 ? nil : code, reason: reason)
            }

            throw error
        }
    }

    func send(_ text: String) async throws {
        try await task.send(.string(text))
    }

    func close(code: Int, reason: String) async {
        let first = finished.update { value -> Bool in
            defer { value = true }

            return !value
        }

        guard first else { return }

        task.cancel(with: URLSessionWebSocketTask.CloseCode(rawValue: code) ?? .normalClosure, reason: Data(reason.utf8))
        session.finishTasksAndInvalidate()
    }
}

private extension Latch {
    /// A latch that raises itself after `seconds`.
    static func after(_ seconds: TimeInterval) -> Latch {
        let latch = Latch()

        Task {
            try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
            latch.raise()
        }

        return latch
    }
}
#endif
