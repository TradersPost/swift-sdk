import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// The mark of a failure whose request never left: the connection was not opened.
enum NeverSent {
    static let key = "TradersPostRequestNeverSent"

    static func marked(_ error: URLError) -> Bool {
        error.userInfo[key] as? Bool == true
    }
}

#if !canImport(FoundationNetworking)
/// The client's own session, telling of each failed request whether it was ever sent. A connection that never opens ends in the same
/// `timedOut` as an answer that never comes, and only the task's metrics tell them apart. Foundation on Linux collects none.
struct WatchedSession: URLSessionProtocol {
    let session: URLSession

    func dataTaskFromProtocol(with request: URLRequest, completionHandler: @escaping @Sendable (Data?, URLResponse?, (any Error)?) -> Void) -> URLSessionDataTaskProtocol {
        let watch = SendWatch()
        let task = session.dataTask(with: request) { data, response, error in
            completionHandler(data, response, watch.marking(error))
        }
        // What this delegate does not implement (redirects, certificates) is still asked of the session's.
        task.delegate = watch

        return task
    }
}

/// The delegate of one task. The session hands it the metrics before it completes the task.
private final class SendWatch: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private var unsent = false

    func urlSession(_ session: URLSession, task: URLSessionTask, didFinishCollecting metrics: URLSessionTaskMetrics) {
        lock.lock()
        defer { lock.unlock() }

        let transactions = metrics.transactionMetrics
        unsent = !transactions.isEmpty && transactions.allSatisfy { $0.requestStartDate == nil && $0.requestEndDate == nil }
    }

    func marking(_ error: (any Error)?) -> (any Error)? {
        lock.lock()
        defer { lock.unlock() }

        guard unsent, let failure = error as? URLError else { return error }

        var info = failure.userInfo
        info[NeverSent.key] = true

        return URLError(failure.code, userInfo: info)
    }
}
#endif
