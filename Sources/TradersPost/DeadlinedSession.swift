import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Ends a request that has not completed when its `timeoutInterval` is over. `URLSession` counts that interval between two pieces of an
/// answer, so a body that drips would keep the call for as long as it drips.
struct DeadlinedSession: URLSessionProtocol {
    let inner: any URLSessionProtocol

    func dataTaskFromProtocol(with request: URLRequest, completionHandler: @escaping @Sendable (Data?, URLResponse?, (any Error)?) -> Void) -> URLSessionDataTaskProtocol {
        let expired = Locked(false)
        let timer = Locked<Task<Void, any Error>?>(nil)
        let task = inner.dataTaskFromProtocol(with: request) { data, response, error in
            timer.value?.cancel()

            // What it was cancelled for, with whatever the session said of it (that it was never sent).
            if expired.value, let cut = error as? URLError {
                completionHandler(data, response, URLError(.timedOut, userInfo: cut.userInfo))
            } else {
                completionHandler(data, response, error)
            }
        }
        let seconds = request.timeoutInterval
        let sent = Cancellable(task: task)

        timer.update { timer in
            timer = Task {
                try await Task.sleep(nanoseconds: UInt64(seconds * 1e9))
                expired.update { $0 = true }
                sent.task.cancel()
            }
        }

        return task
    }
}

/// A task of a session, which may be cancelled from anywhere.
private struct Cancellable: @unchecked Sendable {
    let task: URLSessionDataTaskProtocol
}
