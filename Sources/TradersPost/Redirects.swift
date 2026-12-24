import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

// The API never redirects, and a followed redirect would send an order, its `Idempotency-Key` and the token again, possibly to another
// host. So no redirect is followed: the 3xx is the answer, and the call fails with it.

/// Refuses every redirect. It is the delegate of one task on a session of the caller (Apple platforms), and so asks nothing else: what
/// the caller's delegate does about certificates stays.
class RefusesRedirects: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

/// The delegate of the client's own session: no redirect, and the certificates the client was told to trust.
final class ClientSessionDelegate: RefusesRedirects, @unchecked Sendable {
    private let trust: TrustedCertificates?

    init(_ trust: TrustedCertificates?) {
        self.trust = trust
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
}

#if !canImport(FoundationNetworking)
/// A session of the caller, with redirects refused for each task. Foundation on Linux ignores the delegate of a single task, so there
/// a session of the caller follows redirects as it is configured to.
struct RedirectRefusingSession: URLSessionProtocol {
    let session: URLSession

    func dataTaskFromProtocol(with request: URLRequest, completionHandler: @escaping @Sendable (Data?, URLResponse?, (any Error)?) -> Void) -> URLSessionDataTaskProtocol {
        let task = session.dataTask(with: request, completionHandler: completionHandler)
        task.delegate = RefusesRedirects()

        return task
    }
}
#endif
