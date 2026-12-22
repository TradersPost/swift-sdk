import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import TradersPost

// The sign-in of a web app that acts for other people. Everything here is fake and nothing leaves the process: a URLProtocol stub
// stands in for the API. In your app, leave `session:` out and use the client id you registered.
final class FakeAPI: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        let body = #"{"access_token":"fake-access","token_type":"Bearer","expires_in":3600,"refresh_token":"fake-refresh","scope":"read:account read:trading"}"#
        let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "application/json"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
}

let configuration = URLSessionConfiguration.ephemeral
configuration.protocolClasses = [FakeAPI.self]

do {
    // 1. Make the helpers for your app. A secret makes it a confidential app (`clientSecret:`); a public app leaves it out.
    let oauth = try OAuth(OAuthConfig(clientID: "fake-client-id", session: URLSession(configuration: configuration)))

    // 2. Build the authorization request: keep `state` and `codeVerifier` in the person's session on your server, never in the address.
    let redirectURI = "https://app.example.test/callback"
    let request = try oauth.newAuthorizationRequest(redirectURI: redirectURI, scopes: Scope.defaults)

    // 3. The person approves and is sent back to your redirect address. Here the redirect is made up, with the issuer of the server.
    print("Send the person to", request.url.host ?? "")
    let issuer = "https://api.example.test"
    let callback = "\(redirectURI)?code=fake-code&state=\(request.state)&iss=https%3A%2F%2Fapi.example.test"

    // 4. Read the redirect: it gives the code only when the state and the issuer are the expected ones.
    let code = try OAuth.parseCallback(callback, state: request.state, issuer: issuer)

    // 5. Trade the code for tokens (it works once).
    var tokens = try await oauth.exchange(code: code, redirectURI: redirectURI, codeVerifier: request.codeVerifier)

    // 6. Use the access token as the token of the client: `TradersPostClient(token: tokens.accessToken)`. Print the scopes, never a token.
    print("Signed in with", tokens.scopes.map(\.rawValue).joined(separator: " "))

    // 7. Renew it when it is (nearly) expired. The margin here is 2 hours, so the fake token of 1 hour takes the refresh path; use a
    // minute or so in your app. The refresh token rotates: store the new one.
    if tokens.isExpired(margin: 7200) {
        tokens = try await oauth.refresh(refreshToken: tokens.refreshToken)
        print("Renewed, valid until", tokens.expiresAt.map { "\($0)" } ?? "never")
    }
} catch let error as OAuthError {
    // The server refused (`invalid_grant`, `access_denied`, ...), or the redirect was not the answer to this request.
    print("OAuth refused:", error.code, "HTTP", error.status)
} catch let error as TradersPostError {
    // The server could not be reached (`connection`, `timeout`), or an argument was wrong.
    print("Request failed:", error.kind)
}
