import Foundation

/// Hands out streaming sessions so that the market and the trading stream of one client open one session between them, not two.
///
/// One session response holds a ticket for each endpoint, and a ticket works once. A session opened for one endpoint is therefore given
/// to the other endpoint too when that one asks within `shareWindow`, and only while the ticket it takes has more than `minimumLife` left.
/// Each endpoint takes its own ticket once: an endpoint that asks again (a reconnect) gets a new session, which the other endpoint may in
/// turn share. A failed request is not remembered. Opening is serialized, so two streams that start together make one request.
///
/// `TradersPostClient.stream` uses one pool for each client. It is public for a stream made from `TradersPostStream.init` with sessions
/// of your own.
public actor StreamSessionPool {
    /// How long after a session was opened the other endpoint may still take its ticket.
    public static let shareWindow: TimeInterval = 10

    /// The least a ticket must have left to be handed out: it has to survive the connect.
    public static let minimumLife: TimeInterval = 10

    private struct Opened {
        let session: StreamingSession
        let at: Date
        var taken: Set<StreamEndpoint>
    }

    private let open: @Sendable () async throws -> StreamingSession
    private var latest: Opened?
    private var opening: Task<StreamingSession, any Error>?

    /// - Parameter open: Opens a session: one request to the API.
    public init(open: @escaping @Sendable () async throws -> StreamingSession) {
        self.open = open
    }

    /// A session whose ticket for `endpoint` has not been used: the one the other endpoint opened a moment ago, or a new one.
    public func session(for endpoint: StreamEndpoint, clock: any StreamClock) async throws -> StreamingSession {
        // Behind the request that is under way: it may be the one this endpoint can share. Its failure is the failure of the stream that
        // asked, not of this one: this one asks for itself next.
        while let pending = opening {
            _ = try? await pending.value
        }

        // Given up while it waited: it asks for nothing.
        try Task.checkCancellation()

        if let shared = share(for: endpoint, at: clock.now) {
            return shared
        }

        // The request ends its own bookkeeping before it completes, so whoever waits behind it finds `opening` cleared (awaiting a task that
        // is done does not suspend: a waiter that looped on a flag the finished task had not cleared yet would never let it run).
        let request = Task { [open] () async throws -> StreamingSession in
            do {
                let session = try await open()
                self.opened(session, for: endpoint, at: clock.now)

                return session
            } catch {
                self.failed()

                throw error
            }
        }
        opening = request

        // Cancelled with whoever asked for it: a stream that stops leaves no request behind. One waiting behind then asks for itself.
        return try await withTaskCancellationHandler {
            try await request.value
        } onCancel: {
            request.cancel()
        }
    }

    private func opened(_ session: StreamingSession, for endpoint: StreamEndpoint, at now: Date) {
        latest = Opened(session: session, at: now, taken: [endpoint])
        opening = nil
    }

    private func failed() {
        opening = nil
    }

    private func share(for endpoint: StreamEndpoint, at now: Date) -> StreamingSession? {
        guard var opened = latest, !opened.taken.contains(endpoint), now.timeIntervalSince(opened.at) <= Self.shareWindow else {
            return nil
        }

        let ticket = endpoint == .market ? opened.session.endpoints.market : opened.session.endpoints.trading

        guard let ticket, ticket.expiresAt.timeIntervalSince(now) > Self.minimumLife else {
            return nil
        }

        opened.taken.insert(endpoint)
        latest = opened

        return opened.session
    }
}
