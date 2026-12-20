import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
#if canImport(Security)
import Security
#endif

/// Certificate authorities to trust besides the system's, for a server whose certificate your system does not know: a private CA in
/// front of a proxy, or a local development API. Pass them as `trustedCertificates:` to `TradersPostClient` (REST) and to the stream
/// transports (`URLSessionStreamTransport`, and `NIOStreamTransport` of `TradersPostNIO`); `client.stream` hands the client's own to
/// its default transport.
///
///     let ca = try TrustedCertificates(contentsOf: URL(fileURLWithPath: "/etc/ssl/my-ca.pem"))
///     let client = try TradersPostClient(baseURL: apiURL, trustedCertificates: ca)
///
/// The certificates are added to the system's roots, never instead of them, and the host name is still checked. They are
/// certificates (public), not keys: a certificate of the authority that signed the server's, or the server's own.
public struct TrustedCertificates: Sendable, Hashable {
    /// The certificates, each as DER.
    public let derCertificates: [Data]

    /// From DER certificates, one `Data` each.
    public init(der certificates: [Data]) throws {
        guard !certificates.isEmpty else {
            throw TradersPostError.configuration("trustedCertificates has no certificate.")
        }

        for certificate in certificates where certificate.first != 0x30 {
            throw TradersPostError.configuration("A trusted certificate is not DER (an ASN.1 sequence). Pass PEM text with TrustedCertificates(pem:).")
        }

        self.derCertificates = certificates
    }

    /// From PEM text: one or more `-----BEGIN CERTIFICATE-----` blocks (a bundle works).
    public init(pem: String) throws {
        var found: [Data] = []
        var current: [Substring]?

        for line in pem.split(whereSeparator: \.isNewline) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)

            if trimmed == "-----BEGIN CERTIFICATE-----" {
                current = []
            } else if trimmed == "-----END CERTIFICATE-----" {
                if let body = current, let data = Data(base64Encoded: body.joined()) {
                    found.append(data)
                } else {
                    throw TradersPostError.configuration("A certificate in the PEM text is not valid base64.")
                }
                current = nil
            } else if current != nil {
                current?.append(Substring(trimmed))
            }
        }

        guard !found.isEmpty else {
            throw TradersPostError.configuration("The PEM text has no -----BEGIN CERTIFICATE----- block.")
        }

        try self.init(der: found)
    }

    /// From a file: PEM (one or more certificates) or a single DER certificate.
    public init(contentsOf url: URL) throws {
        let data: Data

        do {
            data = try Data(contentsOf: url)
        } catch {
            throw TradersPostError.configuration("The certificate file \(url.lastPathComponent) could not be read: \(error.localizedDescription)")
        }

        if let text = String(data: data, encoding: .utf8), text.contains("-----BEGIN CERTIFICATE-----") {
            try self.init(pem: text)
        } else {
            try self.init(der: [data])
        }
    }

    /// Whether this platform's `URLSession` can use them. It is true on Apple platforms. Foundation on Linux has no hook to add a
    /// trust anchor to a `URLSession`: there, add the certificate to the system store (`update-ca-certificates`), or use the NIO
    /// stream transport (`NIOStreamTransport(trustedCertificates:)`), which does take them.
    public static var isSupportedByURLSession: Bool {
        #if canImport(Security)
        return true
        #else
        return false
        #endif
    }
}

#if canImport(Security)
extension TrustedCertificates {
    /// How a `URLSession` is to treat a server-trust challenge: the system's evaluation with these certificates added as anchors.
    func disposition(for challenge: URLAuthenticationChallenge) -> (URLSession.AuthChallengeDisposition, URLCredential?) {
        guard challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust, let trust = challenge.protectionSpace.serverTrust else {
            return (.performDefaultHandling, nil)
        }

        let anchors = derCertificates.compactMap { SecCertificateCreateWithData(nil, $0 as CFData) }

        guard !anchors.isEmpty else {
            return (.cancelAuthenticationChallenge, nil)
        }

        SecTrustSetAnchorCertificates(trust, anchors as CFArray)
        // The system's roots stay trusted: these are added.
        SecTrustSetAnchorCertificatesOnly(trust, false)

        var error: CFError?

        if SecTrustEvaluateWithError(trust, &error) {
            return (.useCredential, URLCredential(trust: trust))
        }

        return (.cancelAuthenticationChallenge, nil)
    }

    /// A `URLSession` delegate that trusts these certificates, for a session you make yourself and pass as `session:`.
    public func sessionDelegate() -> any URLSessionDelegate {
        TrustedCertificatesDelegate(self)
    }
}

final class TrustedCertificatesDelegate: NSObject, URLSessionDelegate, @unchecked Sendable {
    private let trust: TrustedCertificates

    init(_ trust: TrustedCertificates) {
        self.trust = trust
    }

    func urlSession(_ session: URLSession, didReceive challenge: URLAuthenticationChallenge, completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        let (disposition, credential) = trust.disposition(for: challenge)
        completionHandler(disposition, credential)
    }
}
#endif
