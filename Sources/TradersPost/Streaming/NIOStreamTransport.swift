#if os(Linux)
import Foundation
import NIOCore
import NIOHTTP1
import NIOPosix
import NIOSSL
import NIOWebSocket
import WebSocketKit

/// The WebSocket transport of Linux, built on SwiftNIO and WebSocketKit (Foundation on Linux has no working WebSocket). It is the
/// default of `client.stream` there, so you rarely name it; SwiftNIO is built on Linux only. To pass it yourself:
///
///     let stream = client.stream(.market, subscriptions: [.quotes(["AAPL"])], transport: NIOStreamTransport())
///
/// Frames are read by the event loop as they arrive and handed over in order. They are held for the reader without a limit of
/// time, but at most `maxPendingFrames`: a consumer that falls further behind than that is cut off like the server cuts off a slow
/// one (the connection ends as closed with `4509`), and the stream connects again and recovers from the snapshots.
public struct NIOStreamTransport: StreamTransport {
    private let group: any EventLoopGroup
    private let maxFrameSize: Int
    private let maxPendingFrames: Int
    private let trustedCertificates: TrustedCertificates?
    private let connectTimeout: TimeInterval

    /// - Parameters:
    ///   - eventLoopGroup: The event loops to use. Default: the process-wide `MultiThreadedEventLoopGroup.singleton`.
    ///   - maxFrameSize: The largest frame accepted, in bytes. A snapshot is up to 1 MiB: the default is 2 MiB.
    ///   - maxPendingFrames: How many frames may wait for the reader. 10,000.
    ///   - trustedCertificates: Certificate authorities to trust besides the system's (a private CA, a local API). Added to the
    ///     system's roots; the host name is still checked. Unlike `URLSession` on Linux, this works there.
    ///   - connectTimeout: Seconds the gateway has to take the connection and answer the upgrade, before the stream tries again. 10.
    public init(eventLoopGroup: (any EventLoopGroup)? = nil, maxFrameSize: Int = 2 << 20, maxPendingFrames: Int = 10_000, trustedCertificates: TrustedCertificates? = nil, connectTimeout: TimeInterval = 10) {
        self.connectTimeout = connectTimeout
        self.group = eventLoopGroup ?? MultiThreadedEventLoopGroup.singleton
        self.maxFrameSize = maxFrameSize
        self.maxPendingFrames = maxPendingFrames

        self.trustedCertificates = trustedCertificates
    }

    public func connect(_ request: StreamConnectRequest) async throws -> any StreamConnection {
        guard let scheme = request.url.scheme?.lowercased(), scheme == "ws" || scheme == "wss", let host = request.url.host else {
            throw StreamHandshakeFailure(status: nil, message: "The address is not a ws:// or wss:// URL.")
        }

        var headers = HTTPHeaders()
        for (name, value) in request.headers {
            headers.add(name: name, value: value)
        }

        var configuration = WebSocketClient.Configuration()
        configuration.maxFrameSize = maxFrameSize
        configuration.maxAccumulatedFrameSize = maxFrameSize

        if let trustedCertificates {
            let trustedRoots: [NIOSSLCertificate]

            do {
                trustedRoots = try trustedCertificates.derCertificates.map { try NIOSSLCertificate(bytes: Array($0), format: .der) }
            } catch {
                throw StreamTransportUnavailable("A trusted certificate could not be read: \(error)")
            }

            var tls = TLSConfiguration.makeClientConfiguration()
            tls.additionalTrustRoots = [.certificates(trustedRoots)]
            configuration.tlsConfiguration = tls
        }

        let client = WebSocketClient(eventLoopGroupProvider: .shared(group), configuration: configuration)
        let connection = NIOStreamConnection(maxPending: maxPendingFrames)
        let port = request.url.port ?? (scheme == "wss" ? 443 : 80)
        let path = request.url.path.isEmpty ? "/" : request.url.path

        // WebSocketKit waits for the answer to the upgrade without a limit and does not hear a cancellation, so both end the wait here.
        let answered = group.any().makePromise(of: Void.self)
        let timeout = connectTimeout
        let deadline = answered.futureResult.eventLoop.scheduleTask(in: .nanoseconds(Int64(max(0, min(timeout, 86_400)) * 1_000_000_000))) {
            connection.abandon()
            answered.fail(StreamHandshakeFailure(status: nil, message: "The gateway did not answer the connection within \(timeout) seconds."))
        }

        client.connect(
            scheme: scheme,
            host: host,
            port: port,
            path: path,
            query: request.url.query,
            headers: headers,
            onUpgrade: { socket in connection.attach(socket) }
        ).whenComplete { result in
            deadline.cancel()
            answered.completeWith(result)
        }

        do {
            try await withTaskCancellationHandler {
                try await answered.futureResult.get()
            } onCancel: {
                connection.abandon()
                answered.fail(CancellationError())
            }
        } catch let WebSocketClient.Error.invalidResponseStatus(head) {
            let retry = head.headers.first(name: "Retry-After").flatMap(TradersPostError.seconds)

            throw StreamHandshakeFailure(status: Int(head.status.code), retryAfter: retry, message: head.status.reasonPhrase)
        }

        return connection
    }
}

final class NIOStreamConnection: StreamConnection, @unchecked Sendable {
    private let lock = NSLock()
    private var socket: WebSocket?
    private var pending = 0
    private var overflowed = false
    private var abandoned = false
    private let maxPending: Int
    private let frames: AsyncStream<StreamFrame>
    private let continuation: AsyncStream<StreamFrame>.Continuation
    private var iterator: AsyncStream<StreamFrame>.Iterator

    init(maxPending: Int) {
        self.maxPending = maxPending
        let made = AsyncStream<StreamFrame>.makeStream(bufferingPolicy: .unbounded)
        frames = made.stream
        continuation = made.continuation
        iterator = made.stream.makeAsyncIterator()
    }

    var negotiatedSubprotocol: String? { nil }

    /// Called on the event loop when the upgrade is done: from then on the frames are handed over in the order they arrive.
    func attach(_ socket: WebSocket) {
        lock.lock()
        self.socket = socket
        let unwanted = abandoned
        lock.unlock()

        // The connect was given up before the gateway answered: nobody reads this socket.
        if unwanted {
            _ = socket.close(code: .goingAway)

            return
        }

        socket.onText { [self] _, text in enqueue(.text(text)) }
        socket.onBinary { [self] _, buffer in enqueue(.binary(Data(buffer.readableBytesView))) }
        socket.onClose.whenComplete { [self] _ in
            let code = socket.closeCode.map { Int(UInt16(webSocketErrorCode: $0)) }

            lock.lock()
            let slow = overflowed
            lock.unlock()

            continuation.yield(.closed(code: slow ? 4509 : code, reason: nil))
            continuation.finish()
        }
    }

    /// Nobody waits for this connection any more: its socket is closed, now or as soon as there is one.
    func abandon() {
        lock.lock()
        abandoned = true
        let socket = self.socket
        lock.unlock()

        _ = socket?.close(code: .goingAway)
    }

    private func enqueue(_ frame: StreamFrame) {
        lock.lock()
        pending += 1
        let tooMany = pending > maxPending
        if tooMany { overflowed = true }
        let socket = self.socket
        lock.unlock()

        if tooMany {
            _ = socket?.close(code: .policyViolation)

            return
        }

        continuation.yield(frame)
    }

    func receive() async throws -> StreamFrame {
        guard let frame = await iterator.next() else {
            return .closed(code: nil, reason: nil)
        }

        consumed()

        return frame
    }

    private func currentSocket() -> WebSocket? {
        lock.lock()
        defer { lock.unlock() }

        return socket
    }

    private func consumed() {
        lock.lock()
        pending = max(0, pending - 1)
        lock.unlock()
    }

    func send(_ text: String) async throws {
        let socket = currentSocket()

        guard let socket else {
            throw StreamHandshakeFailure(status: nil, message: "The connection is not open.")
        }

        try await socket.send(text)
    }

    func close(code: Int, reason: String) async {
        let socket = currentSocket()

        try? await socket?.close(code: WebSocketErrorCode(codeNumber: code))
    }
}
#endif
