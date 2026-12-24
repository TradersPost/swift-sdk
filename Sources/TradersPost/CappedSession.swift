import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Sends a request on a session of its own and reads at most `limit` bytes of the answer: a larger one is dropped, and the call fails
/// like one whose answer cannot be read. No redirect is followed, as on the client's own session.
struct CappedSession: URLSessionProtocol {
    let trust: TrustedCertificates?
    let limit: Int

    func dataTaskFromProtocol(with request: URLRequest, completionHandler: @escaping @Sendable (Data?, URLResponse?, (any Error)?) -> Void) -> URLSessionDataTaskProtocol {
        let delegate = CappedDelegate(trust, limit: limit, completion: completionHandler)
        let session = URLSession(configuration: .keepingNothing, delegate: delegate, delegateQueue: nil)
        let task = session.dataTask(with: request)

        session.finishTasksAndInvalidate()

        return task
    }
}

/// An answer that was cut off at the size limit. Its description is the SDK's own, so it may be said of any answer.
struct AnswerTooLarge: Error, CustomStringConvertible {
    let limit: Int

    var description: String { "it is larger than \(limit) bytes." }
}

/// Keeps the answer of one task while it is no longer than `limit`. The session calls it on its own serial queue.
///
/// It is no subclass of ``ClientSessionDelegate``: on Linux, a method a subclass adds for a protocol the superclass conforms to is
/// never called (the conformance keeps the protocol's empty default), and the call would not end.
private final class CappedDelegate: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let trust: TrustedCertificates?
    private let limit: Int
    private let completion: @Sendable (Data?, URLResponse?, (any Error)?) -> Void
    private var body = Data()
    private var tooLarge = false

    init(_ trust: TrustedCertificates?, limit: Int, completion: @escaping @Sendable (Data?, URLResponse?, (any Error)?) -> Void) {
        self.trust = trust
        self.limit = limit
        self.completion = completion
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }

    #if canImport(Security)
    func urlSession(_ session: URLSession, didReceive challenge: URLAuthenticationChallenge, completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        guard let trust else {
            completionHandler(.performDefaultHandling, nil)
            return
        }

        let (disposition, credential) = trust.disposition(for: challenge)
        completionHandler(disposition, credential)
    }
    #endif

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard !tooLarge else { return }

        guard data.count <= limit - body.count else {
            tooLarge = true
            body = Data()
            dataTask.cancel()

            return
        }

        body.append(data)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
        if tooLarge {
            completion(nil, task.response, AnswerTooLarge(limit: limit))
        } else {
            completion(body, task.response, error)
        }
    }
}
