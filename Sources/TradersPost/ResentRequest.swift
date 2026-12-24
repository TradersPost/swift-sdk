import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking

// libcurl, which Foundation on Linux sends with, starts a request again on a new connection when a reused one dies before the answer.
// Foundation then sends the headers without the body and waits there until the timeout. It asks the delegate for the body only when
// libcurl starts again, so that question ends the call: a lost connection, of which nothing says whether the write was applied.

/// The client's own session, ending a request that libcurl starts again. The new start never carries the body, and the task is
/// cancelled: a write is not sent a second time.
struct OneSendSession: URLSessionProtocol {
    let session: URLSession

    func dataTaskFromProtocol(with request: URLRequest, completionHandler: @escaping @Sendable (Data?, URLResponse?, (any Error)?) -> Void) -> URLSessionDataTaskProtocol {
        let watch = ResendWatch()
        let task = session.dataTask(with: request) { data, response, error in
            if watch.restarted {
                // Whatever came next answers a request without its body, and says nothing of the one that was sent.
                completionHandler(nil, nil, URLError(.networkConnectionLost))
            } else {
                completionHandler(data, response, error)
            }
        }
        task.delegate = watch

        return task
    }
}

/// The delegate of one task. It stands in for the session's, so it refuses redirects as that one does.
private final class ResendWatch: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    private let state = Locked(false)

    var restarted: Bool { state.value }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, needNewBodyStream completionHandler: @escaping @Sendable (InputStream?) -> Void) {
        state.update { $0 = true }
        // This runs on the task's own queue, which `cancel()` waits for: it is called from another.
        DispatchQueue.global().async { task.cancel() }
        // No body: there is nothing to send again.
        completionHandler(nil)
    }
}
#endif
