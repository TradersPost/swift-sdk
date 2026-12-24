# TradersPost Swift SDK

The Swift client for the [TradersPost API](https://docs.traderspost.io), generated from the API's OpenAPI description. Use it to
read and change your account, strategies, subscriptions, orders and positions from Swift code.

| Property | Value |
|---|---|
| Package | Swift Package Manager (product and module `TradersPost`) |
| Requires | Swift 6.0 or newer (tools 6.0); macOS 12, iOS 15, tvOS 15, watchOS 8 or newer, or Linux. Built and tested with Swift 6.0 and 6.1 on Linux, and on macOS. |
| API | `https://api.traderspost.io`, version 1 (`/v1`) |
| Status | **Preview.** Version 0.5.0 is published to the Swift Package Index. |

## Install

Add the repository as a Swift Package Manager dependency:

```swift
.package(url: "https://github.com/TradersPost/traderspost-swift-sdk", from: "0.5.0")
```

Then add the one library product to your target: `.product(name: "TradersPost", package: "traderspost-swift-sdk")`, and `import TradersPost`. It is the only product: Linux streaming needs nothing more.

If you depend on a checkout by path (`.package(path: "../traderspost-swift-sdk")`), SwiftPM names the package after the directory, so the directory must be called `traderspost-swift-sdk` (or give the product's package name explicitly: `.product(name: "TradersPost", package: "<the directory name>")`).

### Apple platforms and Linux

The client is built on `URLSession` and works the same on both. On Apple platforms it uses the system's networking, proxy and certificate settings. On Linux, `URLSession` lives in `FoundationNetworking`, which the package imports for you: in your own code, import it where you use `URLSession` or `URLProtocol` (for example in tests):

```swift
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
```

In an iOS or macOS app, do not ship a personal token inside the app: let the person sign in with an [OAuth app](https://docs.traderspost.io/docs/developer-resources/public-api-authentication#oauth-apps) instead, and give the client the access token it returns.

## Authentication

Every call sends `Authorization: Bearer <token>`. A token is one of:

- a **personal API token**, made in your account settings, for your own account;
- an **OAuth access token**, which a trader's approval gives your app, for the accounts that approved it.

A token acts for one account and carries the scopes it was given. Live trading needs `write:trading:live`; the default scopes
cover reading, configuration and paper trading. Keep tokens out of source control: read them from the environment. When you
pass no token, `TradersPostClient()` reads `TRADERSPOST_TOKEN`; with neither, building the client throws a `TradersPostError` of kind `.configuration`,
and no call ever sends an empty bearer.

**The default API is production.** Unless you point it elsewhere with `baseURL:`, the client talks to `https://api.traderspost.io`, and a token for a live account trades with real money: set it before you run an example against a
development or staging host, or the token goes to production. The only environment variable the client reads for its
settings is `TRADERSPOST_TOKEN`: no variable changes the address, so a stray one cannot send your token to another server.
A token without `write:trading:live` cannot place a live order whatever the address.

## Sign in with OAuth

An app that acts for other people asks each person to approve it instead of asking for their tokens: the OAuth 2.1 authorization code
flow with PKCE (`S256`), which the API supports with refresh tokens and apps that register themselves. The result is an OAuth access
token for [Authentication](#authentication): the account of the person who approved, and the scopes they approved.
`OAuth` has one call for each step and needs neither a token nor a client. It sends nothing for the steps that need no server.

1. **Make the helpers** with your app: `try OAuth(OAuthConfig(clientID: clientID))`. An app is a client id you registered (`try await oauth.register(name:redirectURIs:)`), or the
   `https` address of a file it hosts (`ClientMetadataDocument` writes it). A server other than production says where its sign-in
   page is: read it with `try await oauth.discover()` and give it to the helpers with `config.withMetadata(metadata)`. Reading it checks that
   the server's `issuer` is exactly the address you asked, character for character. The helpers use `https` for every address; plain
   `http` is accepted only for `localhost`, `127.0.0.1` and `[::1]`.
2. **Build the authorization request** with `try oauth.newAuthorizationRequest(redirectURI:scopes:)`: the address to send the person to, the redirect address you
   registered, and the scopes you ask for (`Scope` and `Scope.defaults`; leave them out and the request names none, which the API reads as the
   two read scopes only; the helpers' default set, which you pass yourself, is read, configuration, paper trading and the two streams,
   never live trading). It returns `url`, `state` and `codeVerifier`. Keep the state and the
   code verifier on your server, in the person's session, **never in the address or the browser**.
3. **Send the person to the address.** They sign in to TradersPost and approve or refuse.
4. **Read the redirect** with `try OAuth.parseCallback(callbackURL, state: state, issuer: issuer)`: it gives the code only when the state is the one you kept and the answer
   comes from the authorization server you asked (the `iss` of RFC 9207). A redirect that repeats `state`, `iss` or `code` is refused.
   When the person said no, or anything is wrong, it raises `OAuthError`, and the code is not used.
5. **Trade the code for tokens** with `try await oauth.exchange(code:redirectURI:codeVerifier:)` and the code verifier. A code works once: using it twice is an
   `invalid_grant` that also revokes the tokens it gave. If the call ends without an answer (a connection or timeout error, or a call
   you cancelled or aborted), or with an answer that cannot be used (a proxy's 5xx, not JSON, too large), the server may already have
   spent the code: start the sign-in again rather than send it twice.
6. **Use the access token** as the token of the client, where you would pass a personal API token ([Authentication](#authentication)).
7. **Renew it** with `try await oauth.refresh(refreshToken:)` before it ends (`tokens.isExpired(margin:)` (the margin is in seconds) says when). The refresh token changes at each renewal:
   **store the new one**, and keep the tokens like passwords. A renewal may ask for fewer scopes than the approval gave, never more.
   A renewal that ends without an answer (a connection or timeout error, or a call you cancelled or aborted), or with an answer that
   cannot be used (a proxy's 5xx, not JSON, too large), may already have spent the old refresh token, and sending a spent one again
   revokes the whole grant: sign the person in again instead of retrying with it.
   A program that renews by itself (a token provider) therefore forgets the refresh token before it sends it, and keeps the new tokens in
   memory before it stores them, so a failure of either step never sends a spent token. It lets a renewal that has started finish and
   keeps its tokens, also when the caller that needed them gives up or the program is about to end.
   Programs that share one stored token need a lock that all of them take. Under it, each reads the stored tokens again and renews only
   if those have expired. It stores them **without** the refresh token before it sends it, so none is there to be sent twice, and stores
   the new tokens before it lets the lock go. If the renewal fails, it puts the old token back and never sends it again itself: another
   program, or a restart, may try it once. A program that finds no refresh token signs the person in again.

The tokens come back as `TokenSet`. The SDK does not store them, does not renew them by itself and does not listen for the
redirect: your app does, in the way its kind of app does it (a web page, a command line tool on a loopback address, a private-use
address scheme on a phone). Printing a `TokenSet` or turning it into JSON leaves the
tokens out on purpose, so store the access token, the refresh token, the expiry and the scopes yourself
(in an encrypted store, like a password) and rebuild the `TokenSet` from them with `TokenSet(accessToken: accessToken, refreshToken: refreshToken, scopes: scopes, expiresAt: expiresAt)`.

**A server-side app with a secret** (a confidential app) passes it to the helpers (`OAuthConfig(clientID: clientID, clientSecret: secret)`, and `clientAuth: .clientSecretBasic` for HTTP Basic), which send it in the body of the
token request, or as HTTP Basic when you choose that: never both. Keep the secret out of source control, as for a token. A public app (a program people
install, a single-page app) has no secret and relies on PKCE.

**Errors.** Every refusal of an OAuth endpoint is `OAuthError`, and it is not an error of a call of the API. It carries
`code`, `description`, `status`, `retryAfter` and `challenge`: `invalid_grant` (a code or refresh token that is used, expired or revoked: sign the person in again),
`invalid_client` (a wrong secret), `invalid_scope`, `invalid_target`, and `temporarily_unavailable` with the wait it asks for when the
token endpoint's limit of 30 requests a minute for each app and address is passed. A server that cannot be reached is the connection or
timeout error of the SDK, as for any call. The helpers never follow a redirect, because a token request carries a secret: an answer that is
a redirect is a `bad_response`. If you give the helpers your own HTTP client, it must not follow redirects either.

```swift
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
```

[`Examples/OAuthSignIn/main.swift`](Examples/OAuthSignIn/main.swift) is compiled by CI.

**On Linux, two limits of Foundation matter here.** A `URLSession` you pass as `session:` follows redirects as you configured it, because Foundation on Linux ignores a delegate set for one task: a redirect on a token request would send the secret on. And `URLSession` there may send a refresh token twice, which revokes the sign-in. So on Linux give `OAuthConfig` no session of your own: leave `session:` unset. If you need one (a proxy, certificate pinning), make a new session, whose delegate refuses redirects, for each refresh or exchange. Without `session:` the helpers use a session that never follows one, on every platform. And a wrong secret sent as HTTP Basic (`.clientSecretBasic`) answers `invalid_client` with status 401 and the `WWW-Authenticate` header in `challenge`, but with a generic `description`, since Foundation on Linux does not hand over the body of that answer. Apple platforms, and `.clientSecretPost`, give the server's own text.

**A token that changes while the program runs.** `tokenProvider:` takes the place of `token:`: the client asks your closure before every
request and before every streaming session, keeps no value and refreshes nothing. Keep the `TokenSet`, refresh it when it `isExpired` and
return `accessToken`. A refresh token works once, and sending a spent one revokes the grant: do one refresh at a time (an actor with one
task for it), forget the refresh token before you send it (a refresh that fails may have spent it, so the person signs in again), and keep
the new tokens in memory before you store them (a store that fails leaves the program with the good ones). A refresh or a code exchange
that ends in a cancellation, a timeout, a connection error or an answer that cannot be used (a `5xx` of a proxy, not JSON, too large) may
have reached the server: count the token or the code as spent. Before the program ends, wait for a running refresh (`finishRefresh()`),
or the new tokens are lost. Several processes that share one stored refresh token take a lock around the refresh, read the stored tokens
again once they have it, and refresh only if those have expired. Under the lock, store the tokens without the refresh token before you send
it, and store the new ones after; if the refresh fails, put the old one back, but never send it again from this process.

```swift
actor Tokens {
    private let oauth: OAuth
    private var tokens: TokenSet
    private var unsent: String? // the refresh token that was never sent
    private let save: @Sendable (TokenSet) throws -> Void
    private var refreshing: Task<TokenSet, any Error>?

    struct SignInAgain: Error {}

    init(oauth: OAuth, tokens: TokenSet, save: @escaping @Sendable (TokenSet) throws -> Void) {
        (self.oauth, self.tokens, self.save, self.unsent) = (oauth, tokens, save, tokens.refreshToken)
    }

    func accessToken() async throws -> String {
        if let refreshing { return try await refreshing.value.accessToken }
        guard tokens.isExpired(margin: 60) else { return tokens.accessToken }
        guard let spent = unsent else { throw SignInAgain() }
        unsent = nil // never sent twice

        // A task of its own, which no call's cancellation or deadline ends, and which stores what it got.
        let task = Task {
            defer { refreshing = nil }
            let new = try await oauth.refresh(refreshToken: spent)
            keep(new)

            return new
        }
        refreshing = task

        return try await task.value.accessToken
    }

    /// Await this before the program ends.
    func finishRefresh() async {
        _ = await refreshing?.result
    }

    private func keep(_ new: TokenSet) {
        tokens = new // in memory first
        unsent = new.refreshToken

        do {
            try save(new) // your storage
        } catch {
            print("The new tokens are not stored: \(error)")
        }
    }
}

let store = Tokens(oauth: oauth, tokens: tokens, save: save)
let client = try TradersPostClient(tokenProvider: { try await store.accessToken() })
// ... your calls ...
await store.finishRefresh()
```

A provider that throws or returns an empty token fails the call with a `.configuration` error before anything is sent, with its error as
`underlying`, so a write is never of unknown outcome because of it. A stream that has never connected ends with that error; once it has
connected, a reconnect or a renewal asks the provider again after its back-off.

**A private certificate authority.** `OAuthConfig(trustedCertificates:)` takes the same `TrustedCertificates` as the client (Apple
platforms; on Linux add the CA to the system store): `OAuthConfig(baseURL: url, clientID: id, trustedCertificates: ca)`.

## Quick start

```swift
import Foundation
import TradersPost

// The token is read from the TRADERSPOST_TOKEN environment variable.
let client = try TradersPostClient()

let strategies = try await client.strategies.list(owned: true)
for strategy in strategies.data {
    print(strategy.name, strategy.enabled)
}
```

[`Examples/Quickstart/main.swift`](Examples/Quickstart/main.swift) is this snippet, and CI compiles it.
[`Examples/DryRunOrder/main.swift`](Examples/DryRunOrder/main.swift) lists strategies, then previews an order.

## The client

`TradersPostClient` is the entry point. It has one property per group of the API (`account`, `brokers`, `connectionAccounts`, `connections`, `options`, `orders`, `positions`, `quotes`, `signals`, `strategies`, `streaming`, `subscriptions`, `tickers` and `trades`) with one method per operation, named for what it does: the name the `tp` command line gives the operation.

Every method is `async throws` and its arguments are labelled.

```swift
let account = try await client.account.get()
let strategy = try await client.strategies.get(id: id)
let order = try await client.orders.create(id: connectionAccountId, body: CreateOrderInput(symbol: "AAPL", side: .buy, quantity: "10", orderType: .market))
```

Requests and responses are the models of the module (`AccountDetails`, `StrategyList`, ...).

The generated `*API` classes and `ErrorResponse` are internal to the package: use the client. The `*Outcome`, `*Written` and `*Previewed` types that carry a dry run's two possible answers are internal: the client's `create`/`previewCreate` pairs are the API.

Ids are strings in the models (`strategy.id`). A method that needs an id takes a `String` or a `UUID`; ids are sent in lower case whichever you pass. Optional id filters (`webhookId:`) take strings: pass `uuid.uuidString`.

A request model has the required fields in its initializer and the optional ones as `var`s, so a long request is built field by field:

```swift
var order = CreateOrderInput(symbol: "AAPL", side: .buy, orderType: .limit)
order.quantity = "10"
order.limitPrice = "190.25"
order.timeInForce = .day
```

or chained, with `with(_:_:)`, which every request model has:

```swift
let order = CreateOrderInput(symbol: "AAPL", side: .buy, orderType: .limit)
    .with(\.quantity, "10")
    .with(\.limitPrice, "190.25")
```

**Clearing a setting.** A nullable optional field of a request is a `NullEncodable`: `.encodeNothing` (the default) leaves it out, `.encodeNull` sends `null`, which clears it, and `.encodeValue(x)` sets it. A literal (`"1000"`, `10`, `true`, `["AAPL"]`) is a value, so only a variable or an enum case needs `.encodeValue`; `with(_:_:)` takes either without it.

```swift
let changes = UpdateStrategyInput(
    quantityCalculationMethod: .encodeValue(.amountPerPosition),
    amountPerPosition: "1000",
    quantity: .encodeNull // "quantity": null
)
_ = try await client.strategies.update(id: id, body: changes)
```

The fields of an order (`CreateOrderInput`, `ModifyOrderInput`) stay plain optionals: an order has nothing to clear.

## Configuration

```swift
let client = try TradersPostClient(
    token: "...",                          // default: the TRADERSPOST_TOKEN environment variable
    tokenProvider: nil,                    // instead of token: a closure that answers the token to send now
    baseURL: nil,                          // default: https://api.traderspost.io
    timeout: 30,                           // seconds a whole request may take
    session: nil,                          // your own URLSession (proxy, pinning, tests)
    userAgentSuffix: "my-app/2.0",         // added to traderspost-swift/<version>
    trustedCertificates: nil,              // a private CA: try TrustedCertificates(contentsOf:)
    gatewayURL: nil,                       // streams only: a gateway to connect to (default: the address the session names)
    responseObserver: { info in print(info.status, info.requestId ?? "") } // every answer, for logs
)
```

| Option | Default | |
|---|---|---|
| `tokenProvider` | none | In place of `token`, never with it: asked for the access token before every request and every streaming session. |
| `baseURL` | `https://api.traderspost.io` | Point the client at a local or staging API with this option. |
| `timeout` | `30` | Seconds a whole request may take, from asking the `tokenProvider` to the end of the body: one that has not finished by then, its answer still arriving included, is cut and throws a `.timeout` error (`isTimeout`). On Linux it is rounded up to whole seconds, at least 1. More than a day is a day. |
| `session` | its own `URLSession` | A session you pass is yours to configure and invalidate; the client invalidates the one it made when it is released. The one it makes keeps no cache and no cookies, so no answer is stored or served again. The client follows no redirect (the 3xx is the error of the call); on Linux, a session you pass follows redirects as you configured it, so give it a delegate that refuses them. It must not send a request again by itself (a `URLProtocol` of yours that retries): an order it sends twice may be placed twice. A write that gets no answer through your session is always `outcomeUnknown` and not `retryable`, since the SDK cannot see what the session already sent. |
| `userAgentSuffix` | none | Text added after `traderspost-swift/<version>` in the `User-Agent` of every request (`my-app/2.0`). It is the one way to add to it: `User-Agent` cannot be set in the `headers` of a call, and neither can `Host`. |
| `gatewayURL` | the address the session names | Streams only: connect to this gateway (`wss://relay.internal:8443`) instead of the address a session names; its scheme, host and port replace the session's, a path on it (`https://proxy.example/tp`) is kept in front of the stream path, `http`/`https` mean `ws`/`wss`. A value with a query or credentials throws a configuration error. |
| `trustedCertificates` | none | Certificate authorities to trust besides the system's, for requests and `client.stream`. Apple platforms for requests (on Linux add the CA to the system store); `client.stream` takes it on Linux too. Not together with `session:` (a session is yours: give it `TrustedCertificates.sessionDelegate()`). |
| `responseObserver` | none | Called with a `ResponseInfo` (`status`, lowercased `headers`, `requestId`, `idempotentReplayed`) for every answer, success or not, so a successful call's request id or an idempotent replay can be logged. |

The same in every SDK:

- **Token.** Pass it as `token`, or set `TRADERSPOST_TOKEN`; [Authentication](#authentication) says what happens with neither.
- **Production by default.** The client calls `https://api.traderspost.io` unless you set `baseURL`; [Another environment](#another-environment-development-and-testing) shows the options and the opt-in helper that read an address.
- **Gateway.** `gatewayURL` moves the streams only (a path on it, such as a proxy at `/tp`, is kept in front of the stream path); left out, a stream connects to the address its streaming session names. The ticket is sent to that host: name only one you trust.
- **Timeout.** 30 seconds by default, for the headers and the body of one request.
- **Sharing.** `TradersPostClient` is `Sendable`: make one and share it between tasks. There is nothing to close.

## Another environment (development and testing)

A client talks to production unless you say otherwise ([Authentication](#authentication)). Pointing it elsewhere is always explicit, in one of
three ways, and the SDK never reads an address from the environment on its own.

1. **Options**: `baseURL` for the API and `gatewayURL` for the stream gateway (see [Configuration](#configuration)).
2. **The opt-in helper** `TradersPostClient.fromEnvironment()` reads `TRADERSPOST_TOKEN`, `TRADERSPOST_BASE_URL` and `TRADERSPOST_GATEWAY_URL`, and nothing else, when you call it. An argument you pass wins over its variable. An empty variable counts as unset. It is for development, tests and the CI of your own app; a customer-facing app uses `TradersPostClient(token:)`.
3. **A private certificate authority** (a development stack with its own CA): `trustedCertificates:` ([below](#a-private-ca)).

Trust the CA rather than turning certificate verification off: the token travels in every request.

```swift
import Foundation
import TradersPost

// 1. Options: the addresses are only ever what you pass, and a private certificate authority is trusted besides the system's. Requests
//    take a certificate on Apple platforms; on Linux add the CA to the system store and leave `trustedCertificates` out.
let certificates = try TrustedCertificates(contentsOf: URL(fileURLWithPath: "/path/to/dev-ca.pem"))

let staging = try TradersPostClient(
    token: "test-token",
    baseURL: URL(string: "https://api.dev.example.test")!,
    trustedCertificates: certificates,
    gatewayURL: "wss://stream.dev.example.test"
)

// 2. For development, tests and the CI of your own app: TRADERSPOST_TOKEN, TRADERSPOST_BASE_URL and TRADERSPOST_GATEWAY_URL, read only
//    when you call this (an argument still wins; an empty variable is not set).
let fromEnvironment = try TradersPostClient.fromEnvironment(timeout: 10)

print(try await staging.account.get().name)
print(try await fromEnvironment.account.get().name)
```

[`Examples/AnotherEnvironment/main.swift`](Examples/AnotherEnvironment/main.swift) is this snippet, and CI compiles it.

### A private CA

Pass `trustedCertificates: try TrustedCertificates(contentsOf: url)` (PEM or DER), to `TradersPostClient` and to `OAuthConfig` for the [OAuth helpers](#sign-in-with-oauth). It is added to the system's roots, never instead of them, and the host name is still checked. Requests: Apple platforms only (Foundation on Linux has no hook for a trust anchor, so the client throws a `.configuration` error there: add the CA to the system store). Streams: Apple platforms with the default transport, and on Linux with the default `NIOStreamTransport`; the test suite runs a TLS gateway signed by a throwaway CA to prove it.

## Pagination

A list call answers one page: `data` holds the items and `pagination.nextCursor` the cursor of the next page. To walk every item without handling cursors, use the `listAll` form of a list method. It answers a `PagedItems<Item>`, an `AsyncSequence` of the items. It requests a page only when the loop needs one, so you can stop early and the requests stop with you: nothing is read ahead, and no helper collects everything (each page is one request, so you decide how many to make). It keeps the filters you set, `limit` sets the size of a page, and the walk ends when the API says there is no next page or a page repeats its cursor. An error from the API throws from the loop. Quotes and the expirations and strikes of options are not paged, so there is no next page to ask for: a call quotes at most 25 symbols, and strikes are the 12 rows nearest the current price unless you ask for more (200 at most).

```swift
for try await strategy in client.strategies.listAll(owned: true, limit: 100) {
    print(strategy.name)
}
```

## Per-call options

The options of a call apply to that call only; the client is untouched.

Every operation takes a `RequestOptions` as its last argument, after its own arguments (and after `idempotencyKey:` of a write). It is optional, and a call without it is unchanged.

| Option | Meaning |
|---|---|
| `timeout` | This call's deadline, for the headers **and** the body, instead of the client's. In seconds. |
| `idempotencyKey` | A write only: the key this call is sent with, instead of the random one. A read or a preview given one is an invalid-argument error, since a key means nothing there. The `idempotencyKey:` argument wins when both are given. The error is a `TradersPostError` of kind `.invalidArgument`. |
| `headers` | Extra request headers for this call (a trace id). `Authorization`, `Content-Type`, `Accept`, `User-Agent` and `Idempotency-Key` are the SDK's (add to the User-Agent with the client's own option): naming one is an invalid-argument error, and nothing is sent. `Host` is the SDK's too. The error is a `TradersPostError` of kind `.invalidArgument`. |
| `onResponse` | A callback that receives the status, the headers and the request id of the final answer, an error answer included. |
| Cancelling: cancelling the task | A read then throws `CancellationError`; a write that may have been sent throws a `TradersPostError` with `outcomeUnknown` (see below). |

```swift
let order = try await client.orders.create(
    id: connectionAccountId,
    body: body,
    options: RequestOptions(
        timeout: 5,                          // this call's deadline in seconds, for the headers and the body
        idempotencyKey: "signal-4711",       // a write only; the `idempotencyKey:` argument wins when both are given
        headers: ["X-Trace-Id": traceId],    // extra headers; never Authorization, Content-Type, Accept, User-Agent, Host or Idempotency-Key
        onResponse: { info in print(info.status, info.requestId ?? "") }
    )
)
```

`listAll` passes the options to every page request. There is no per-call retry option: the SDK never retries.

## Dry runs

An operation that changes something and can be previewed comes as two methods: `enable` does it and answers what
it came to, and `previewEnable` sends the same request as a dry run (`dry_run=true`), changes **nothing** and answers
what the call would do. The API wraps a dry run as `{dry_run, result, preview}`; the SDK takes the member out for you, so a preview
is a model of its own (such as `StrategyTogglePreview`), never an envelope you have to take apart. A preview needs the same scopes
as the write. It changes nothing, so it takes no idempotency key.

```swift
let preview = try await client.strategies.previewEnable(id: id)
print(preview.wouldChange.map(\.name))

let enabled = try await client.strategies.enable(id: id)
```

[`Examples/DryRunOrder/main.swift`](Examples/DryRunOrder/main.swift) previews an order and handles the error.

### What a preview throws and what it reports

A preview answers a result when the request is well formed and the API can judge it, and throws when it cannot read the request at all. Both are the API's answers to the same dry run, and the SDK does not turn one into the other, so a failed call is never hidden in a result you might not check:

* **Reported in the result** (a `200`; `blockedBy` lists every reason, and sending the order is refused with the same reasons): a price off the tick increment, a limit order without `limitPrice`, a stop order without `stopPrice`, a `limitPrice` on a market order. Check `plan.blockedBy.isEmpty` before you send.
* **Thrown as `TradersPostError`** (a `422`): a field that is not the right type or out of range (`kind == .validation`, `code == "validation_failed"`, read `fieldErrors`: a quantity that is not a decimal string or is 0 or less, a negative price, an unknown `side`), and a symbol TradersPost does not know (`code == "ticker_not_found"`).

```swift
do {
    let plan = try await client.orders.previewCreate(id: accountId, body: body)
    if !plan.blockedBy.isEmpty { print("would be refused:", plan.blockedBy) }
} catch let error as TradersPostError where error.kind == .validation {
    print("not a valid request:", error.fieldErrors.map(\.message))
}
```

## Errors

Every call throws one type, `TradersPostError`. Its `kind` says what went wrong, and the other members carry what the API answered.

There is one kind for each status in the table below, and any other status has its own kind, so no refusal is lost. Connection, timeout, configuration and invalid-argument errors are not answers of the API: no whole answer arrived, or nothing was sent.

| Status | `kind` | When |
|---|---|---|
| 400 | `.badRequest` | the request is malformed (a cursor that is not one, a body that is not JSON) |
| 401 | `.authentication` | the token is missing, wrong, expired or revoked |
| 402 | `.paymentRequired` | the plan does not include it |
| 403 | `.permission` | the token lacks a scope, or the account may not do this |
| 404 | `.notFound` | there is no such thing on this account |
| 409 | `.conflict` | the call conflicts with the state, or its `Idempotency-Key` is in use by a call still running (`idempotency_in_progress`) |
| 422 | `.validation` | a value is refused: `fieldErrors` lists each field and why; the list is empty when the whole request is refused (`order_refused`, `idempotency_key_reused`), so switch on the code |
| 429 | `.rateLimited` | too many requests; `retryAfter` says how long the API asks to wait |
| 5xx | `.server` | the API or a broker behind it failed |
| any other (405, 410, 413, ...) | `.other`, with the status kept in `status` | a refusal without a kind of its own |
| 2xx | `.decoding` | the answer cannot be read as what the operation documents |
| none | `.connection` | no whole answer arrived: refused, reset, cut off, DNS, TLS |
| none | `.timeout` (`isTimeout`) | the deadline passed, before the headers or while the body was read |
| none | `.configuration` | the client was built without a token, or with an option that cannot work: nothing was sent |
| none | `.invalidArgument` | an argument the client refuses before sending it: nothing was sent |

```swift
do {
    _ = try await client.strategies.get(id: id)
} catch let error as TradersPostError {
    switch error.kind {
    case .authentication:  print("the token is not valid")                    // 401
    case .paymentRequired: print("the plan does not include it")           // 402
    case .permission:      print("the token cannot do this")                  // 403
    case .notFound:        print("no such strategy")                          // 404
    case .conflict:        print("conflicts with the current state")          // 409
    case .validation:      print(error.fieldErrors.map { "\($0.field): \($0.message)" }) // 422
    case .rateLimited:     print("wait \(error.retryAfter ?? 1) seconds")     // 429
    case .server:          print("the API failed", error.requestId ?? "")     // 5xx
    case .connection:      print("no answer", error.underlying as Any)      // refused, reset, DNS, TLS
    case .timeout:         print("no answer in time", error.outcomeUnknown)  // the deadline passed
    default:               print(error)
    }
}
```

What an error holds (the status, the headers, the body and the problem only when the API answered):

| Member | Holds |
|---|---|
| `status` | the HTTP status (`nil` when there was no answer) |
| `code` | the API's stable problem code (`not_found`, `validation_failed`, `rate_limited`, ...): switch on it, not on the message |
| `message` | what happened in a sentence: the problem's `detail`, else its `title`. Headers are never in it; for an error answer that is not a problem (a proxy's HTML page) it is `HTTP <status>` and the first 300 characters of the body. |
| `problem` | the parsed `application/problem+json` body |
| `requestId` | the id to quote to TradersPost support (the problem's, else the `X-Request-Id` header) |
| `retryAfter` | how long the API asked to wait, from `Retry-After` as seconds or as an HTTP date (a `TimeInterval`; `nil` when absent) |
| `headers` | all the headers of the answer |
| `rawBody` | the body of the answer, not parsed |
| `idempotencyKey` | for a write, the `Idempotency-Key` it was sent with (yours, or the one the SDK made), also when no whole answer came; empty for a read |
| `retryable` | advice: whether sending the same call again is safe (below) |
| `outcomeUnknown` | whether a write may have been applied (below) |

`underlying` is the failure underneath (a `URLError` for a connection or timeout error). The scopes a 403 lists are in `error.problem?.requiredScopes`. When an answer cannot be read, the kind is `.decoding`, the message names where (`data[2].side: ...`) and `underlying` is the `DecodingError`. An answer to a write that cannot be read has `outcomeUnknown` true. Cancelling the task of a read, or of a write that was not sent yet, throws `CancellationError`. Cancelling a write that may have been sent throws a `TradersPostError` (kind `.connection`, `underlying` a `CancellationError`) with its `idempotencyKey` and `outcomeUnknown` true.

One write does not answer its first result again. A `client.strategies.rotateWebhook` whose answer has no URL throws the kind `.secretNotReplayed` (`code` `secret_not_replayed`, `outcomeUnknown` false): the rotation was applied. A repeated key answers that way, as the new URL is a secret the API does not keep for a replay. Read it with `client.strategies.getWebhook`. Do not rotate again with a new key, which replaces the URL again.

An error of a successful answer keeps its body in `rawBody`, except for the calls whose answer is a secret (`strategies.getWebhook`, `strategies.rotateWebhook`, a stream session): there `rawBody` and `underlying` are nil for a 2xx answer, and the message says the body is left out. No message of the SDK repeats what a successful answer said. Of a compressed error answer that could not be unpacked, `rawBody` may be empty, partial or still packed (on Linux it is nil, as the status is).

A write that gets no answer is a `.connection` or `.timeout` error with `outcomeUnknown` true unless the request was certainly not sent, which the SDK can only know of its own session (on Linux it cannot see that even there, so a connection that could not be opened, a host that is not found included, leaves a write unknown too): through a `session:` of yours it is always `outcomeUnknown` true and not `retryable`. Your session must not send a write again by itself, as an order sent twice may be placed twice. A write whose error answer is cut off is `outcomeUnknown` true too, as is one answered by a `5xx` whose compressed body cannot be read. An error that is not the system's (`URLError`, a POSIX or CFNetwork error) is not kept in `underlying`, because printing it would print what it holds: the message names its domain and code.

With a `tokenProvider`, the call's `timeout` covers it too. A provider that does not answer in time ends the call with a `.timeout` error that says nothing was sent: `outcomeUnknown` is false and repeating the call is safe, an order included.

`retryable` is advice only: the SDK never retries a call, you decide. **`outcome_unknown`** is true only for a write that may have been applied and for which there is no definitive answer: a problem body that says `outcome_unknown: true` marks a write so on any status, a `4xx` included, as is a write answered `409` `idempotency_in_progress` (or a `409` whose body names no code), and a read and a preview never are; [Retries and idempotency](#retries-and-idempotency) says when, and what to do then.

## Retries and idempotency

**The SDK never retries a call: handle a failure yourself.** One call is one request: no repeat, no backoff, no sleeping on `Retry-After`, and no
option to turn retries on. Whether to repeat a call, when and how many times is yours to decide. A timeout, a `429`, a `5xx` or a lost connection
fails the call at once with an error (`TradersPostError`), and it holds what you need to decide (see [Errors](#errors)). The timeout covers
the whole answer, headers and body.

Every write (`POST`, `PUT`, `PATCH`, `DELETE`) carries an `Idempotency-Key`: a random UUID for each call, or yours (`idempotencyKey:` on the call). The error of a
failed write names the key it was sent with (`error.idempotencyKey`). To repeat a write, send it again with the **same** key: the API answers the first
result if the call was applied and applies it once if not, so nothing is done twice. A new key is a new call. The API keeps a key for 24 hours and answers a
repeated key with the first result and the header `Idempotent-Replayed: true`. One answer is not repeated in full: the new URL of a rotated
strategy webhook is a secret, so a repeated key of that call says the rotation was applied and leaves the URL out, and the SDK reports it as an
error with the code `secret_not_replayed`. Read the URL with the get-webhook call (`GET /v1/strategies/{id}/webhook`); do not
rotate again with a new key, which replaces the URL again. A call that failed before anything was applied does not use its key up. When
the answer says the key is kept (`Idempotency-Key-Kept: true`) the call may have been applied: the same key is refused with a `409`
`idempotency_in_progress` until the first call is settled, so read the state first. A missed order is better than a duplicate one.

```swift
do {
    _ = try await client.orders.create(id: connectionAccountId, body: body, idempotencyKey: "signal-4711")
} catch let error as TradersPostError where error.kind == .rateLimited {
    // The API says how long to wait; the SDK did not wait for you.
    try await Task.sleep(nanoseconds: UInt64((error.retryAfter ?? 1) * 1_000_000_000))

    // The same request with the same key: the answer to the first call if it was applied, never a second order.
    _ = try await client.orders.create(id: connectionAccountId, body: body, idempotencyKey: error.idempotencyKey)
}
```

`error.retryable` is **advice only**, and the SDK never acts on it. It is true only where repeating the same call (a write: with the same idempotency key)
is safe:

- A read: after a `429`, `502`, `503` or `504`, and when no whole answer came (a timeout included).
- A write: only after a `429`, after a `503` that carries `Retry-After` and does not say `outcome_unknown` or `Idempotency-Key-Kept: true`, and after a
  connection that failed before the request was sent (host not found, connection refused).
- A write that reaches a broker (placing, modifying or cancelling an order, cancelling all orders, closing a position, closing all positions, and the
  previews of them): only after a `429` (the API's own rate limit, nothing reached the broker) or a connection that failed before the request was sent,
  never after a `503`.
- It is false for a write after a bare `502`, `503` or `504`, a timeout, a lost connection or a body that stalled (it may have been applied: read the
  state, then decide), and for every other `4xx`.

`error.outcomeUnknown` is true only for a **write** that may have been applied, with no definitive answer. A problem body that says
`outcome_unknown: true`, or an answer with `Idempotency-Key-Kept: true`, marks a write unknown on **any** status, a `422` or a `500` included. It is also true for a write after a timeout, a lost connection or a
stalled body once the request was sent, a success answer that cannot be read, a `408`, or a bare `502`, `503` or `504` (a `503` without `Retry-After`); a `500` or any other `5xx` never counts on its own for a write that does not reach a broker. For a write
that reaches a broker (the list above) any `5xx` (`500`, `502`, `503` with or without `Retry-After`, `504`) and a `408` leave the outcome unknown,
whatever `Retry-After` or the body say: the API cannot tell whether the order reached the broker. A `5xx` whose
compressed body cannot be read leaves any write of unknown outcome, also with `Retry-After`: the unread body may have said so. It is never true for a read or a preview (a dry run
changes nothing), whatever the answer says, nor for a failure before the request was sent, nor for a `429` or another `4xx` whose body and headers do not say it
(one exception, below), and never together with the advice to retry. **When the
outcome is unknown the call may have been applied: read the state, or repeat it with the same idempotency key; never repeat it with a new key.**

The exception is a write answered `409` `idempotency_in_progress`, or a `409` whose body names no code: its outcome is unknown too, because the answer does not say whether the first
call was applied. That code comes when a key is used again while the first call is still running (also when the HTTP library underneath sent the same request
a second time over a connection that had died), or when the key was kept by a call that may have been applied. With `Retry-After` the first call is
still running: wait that long and send the same request with the same key. Without `Retry-After` the same key is not run again: read the state, and
only if the change did not happen send it with a new key.

Pass your own `idempotencyKey:` when you may call from more than one place. A preview (a dry run) changes nothing and is sent without an `Idempotency-Key`. An empty key is replaced by a random one.

## The HTTP answer

A call answers the model, not the HTTP response. To read how the API answered (the status, the headers such as the rate limit, the request id to quote when you ask for help, and whether a repeated write was answered from its saved result by its `Idempotency-Key`), wrap the call in `client.withResponse`:

```swift
let (order, response) = try await client.withResponse { try await client.orders.create(id: id, body: body) }
print(response.requestId ?? "", response.idempotentReplayed)
```

The response is the last answer of the call. The `responseObserver` of the client sees every answer of every call.

A call that fails gives you an error that carries the status, the headers and the request id (see Errors).

## Decimals

Money, quantities and prices are decimal strings on the wire and stay strings in every answer, so no digit is rounded or lost (`"190.45"`). The API takes a plain decimal in a request: digits, an optional minus sign and a fraction, no exponent. A request takes a `Decimal` wherever it takes a decimal string, through `with(_:_:)`; it is sent as its exact plain decimal string, never in scientific notation and never through a `Double` (`0.1 + 0.2` as `Decimal` is `"0.3"`, `1E30` is `"1000000000000000000000000000000"`, a negative zero is `"0"`). `Decimal(plain: answer.price)` reads an answer back (`nil` when it is not a plain decimal).

Do not build an amount from a binary float: `0.1 + 0.2` is not `0.3`.

```swift
let order = CreateOrderInput(symbol: "AAPL", side: .buy, orderType: .limit)
    .with(\.quantity, Decimal(10))
    .with(\.limitPrice, Decimal(string: "189.10")!)
```

## Streaming

Streaming gives you real-time **quotes, orders and positions** over WebSockets, as typed messages. It speaks the protocol of the
[streaming guide](https://docs.traderspost.io/docs/developer-resources/public-api-streaming), and a stream only reads: it never places,
changes or cancels an order. Decimals are strings, as everywhere in the SDK.

The API has two endpoints, one for market data and one for trading, and the token needs the scope of each one you use:

| Endpoint | Carries | Scope |
|---|---|---|
| market | `quotes` | `stream:market` |
| trading | `orders` and `positions` | `stream:trading` |

A **session** (`POST /v1/streaming/sessions`) lists the endpoints your token may use with one single-use **ticket** for each, the
`accounts` it can carry (with the `channels` each may receive) and the `limits` of your plan. The SDK opens a session for every connection,
connects each socket with its ticket, subscribes, and opens only the sockets your subscriptions need: quotes use the market endpoint,
orders and positions the trading endpoint. A plan allows a few connections for each endpoint (the `limits` of the session say how many), and
a newer connection beyond that closes the oldest with `4409`.

`client.stream(_:subscriptions:)` opens a live WebSocket stream and gives it to you as an `AsyncSequence` of `StreamEvent`. It opens a session, connects, subscribes, keeps the connection alive, renews its ticket before it ends and reconnects after a failure, so the loop below is all there is to write:

```swift
import Foundation
import TradersPost

// The token is read from the TRADERSPOST_TOKEN environment variable and needs the stream:market scope.
let client = try TradersPostClient()

// The WebSocket is URLSessionWebSocketTask on Apple platforms and SwiftNIO on Linux: nothing to choose.
let stream = client.stream(.market, subscriptions: [.quotes(["AAPL", "BTC-USD"])])

do {
    for try await event in stream {
        switch event {
        case let .message(.quote(quote)):
            print(quote.quote.symbol, quote.quote.bid ?? "-", quote.quote.ask ?? "-")
        case let .message(.error(refused)):
            // A command was refused; the stream ends by itself only when no subscription is left.
            print("refused:", refused.code, refused.message)
        case let .message(.unknown(message)):
            print("a message this version does not know:", message.type ?? "?")
        case let .reconnecting(reconnect):
            print("reconnecting in", reconnect.delay, "seconds")
        default:
            break
        }
    }
} catch let error as TradersPostStreamError {
    print("the stream ended:", error.kind, error.message)
    throw error
}
```

[`Examples/StreamQuotes/main.swift`](Examples/StreamQuotes/main.swift) is this snippet, and CI compiles it. Orders and positions come on the trading endpoint, with a snapshot first:

```swift
import Foundation
import TradersPost

// The token is read from the TRADERSPOST_TOKEN environment variable and needs the stream:trading scope.
let client = try TradersPostClient()

// Orders and positions arrive on the trading endpoint: a snapshot first, then each change as it happens.
let stream = client.stream(.trading, subscriptions: [.ordersAndPositions()])

do {
    for try await event in stream {
        switch event {
        case let .message(.snapshot(snapshot)):
            switch snapshot.items {
            case let .orders(orders): print("snapshot of", orders.count, "orders")
            case let .positions(positions): print("snapshot of", positions.count, "positions")
            }
        case let .message(.order(update)):
            print(update.event, update.order.symbol, update.order.status, update.order.filledQuantity)
        case let .message(.position(update)):
            print("position", update.change.symbol, update.change.quantity)
        case let .message(.error(refused)):
            // A command was refused; the stream ends by itself only when no subscription is left.
            print("refused:", refused.code, refused.message)
        case let .reconnecting(reconnect):
            // The stream reconnects by itself and sends a new snapshot: replace what you hold.
            print("reconnecting in", reconnect.delay, "seconds")
        default:
            break
        }
    }
} catch let error as TradersPostStreamError {
    // A refusal that repeating cannot change: the token lost its scope, or a newer connection replaced this one.
    print("the stream ended:", error.kind, error.closeCode ?? 0, error.message)
    throw error
}
```

[`Examples/StreamOrders/main.swift`](Examples/StreamOrders/main.swift) is this one.

Use `.orders()`, `.positions()` or `.ordersAndPositions()` on `.trading` for order and position updates. A message of a type the SDK does not know, or cannot read, is `.message(.unknown(...))` with the JSON kept, never an error. Enums are open: a new value arrives as `.unrecognized("value")`.

On Apple platforms the stream uses `URLSessionWebSocketTask`. Foundation on Linux has no working WebSocket, so there the stream uses `NIOStreamTransport`, built on SwiftNIO and WebSocketKit. It is the default of `client.stream`: nothing to add or import, and the package's dependencies on SwiftNIO are built on Linux only.

### Subscriptions

A subscription names what to watch:

- `quotes` take `symbols`, and optionally `minIntervalMs`: at most one quote of a symbol in that many milliseconds (the latest one).
- `orders` and `positions` take the `accounts` to follow, and can be narrowed by asset class and, for orders, by event.
- `accounts` is `"all"` (the default, accounts added later included) or a list of connection account ids.
- `sources` are TradersPost's own market data feeds (`massive`, `traderspost`: the `hello` lists them) for `quotes`. They are not accounts,
  they need no account at all, and naming only `sources` leaves `accounts` out.

Every subscription is sent again after each reconnect, so you subscribe once. A subscription over the limits of your plan is refused.

The gateway limits how fast commands may arrive, so the SDK paces what it sends: more than 15 subscriptions take a moment to start (100
take about 11 seconds), and so they do again after a reconnect. Those already accepted deliver meanwhile.

`try await stream.add(.quotes(["TSLA"]))` (or `subscribe`) subscribes while connected, and throws once the stream has ended; `unsubscribe(_:)` and `update(_:_:)` take the handle it returned.

### TradersPost Paper accounts

A TradersPost Paper account is an account like any other, and it **streams quotes only**: its `channels` are `["quotes"]`, there is no
orders or positions stream for it, and naming it for them is refused by the gateway with `insufficient_scope`. A token whose only streamable
account is a Paper account (with `stream:market`) therefore gets a **market-only session**: the market endpoint, no trading endpoint. Its
quotes arrive tagged with the Paper account's id, for `accounts` `"all"` or for its id. `sources` stay available to name TradersPost's own
feeds. For orders and positions, stream a broker account that carries them (a broker's own paper account works), or poll the REST API
for the Paper account.

A subscription to orders or positions on a session with no trading endpoint (the token lacks `stream:trading`, or none of its accounts
carries orders and positions) is never retried: the stream ends at once, without connecting, with an error that says the session has no
trading endpoint. A token with only `stream:trading` and no account that streams orders or positions has no session at all: the API
answers `422` `no_streamable_accounts`.

In Swift: `.quotes(["AAPL"])` (accounts `.all`) or `.quotes(["AAPL"], accounts: .only([paperAccountId]))` delivers quotes tagged with the Paper account's `connectionAccountId`, and `.quotes(["AAPL"], sources: ["massive"])` names one of TradersPost's own feeds (`hello.sources` lists them): a quote from a source has `quote.source.source` set and no `connectionAccountId`.

`client.stream(.trading, ...)` on a session with no trading endpoint fails at once with a `TradersPostStreamError` of kind `.noScope`, whose message says which of the two reasons applies; it does not connect or retry. `TradersPostStreamError.code`, `status` and `requestId` are the API's when a session was refused, so `422 no_streamable_accounts` is `error.code`. For a Paper account, poll `client.orders` and `client.positions`.

### Staying connected

You read messages; the stream does the rest, for each socket on its own:

- **A new session for every connection**, because a ticket works once. It connects with the subprotocol `traderspost.v1` and the ticket,
  waits for `hello`, and subscribes. The market and the trading socket that connect together share one session request (it holds a ticket
  for each endpoint); a reconnect always opens a session of its own.
- **It notices a dead connection**: a `ping` every 20 seconds, and 60 seconds with nothing received end the socket and reconnect.
- **It renews the session** (about 15 minutes long) with `reauthorize` three minutes before it ends, using a new session's ticket, without
  dropping the socket. A renewal that fails is not asked again at once: the socket ends with its session and the reconnect opens the next.
- **It reconnects with a back-off**: before attempt `n` it waits `min(30 s, 1 s * 2^n)` plus up to a second of jitter, and starts again
  from the first wait only after a connection stayed up for 30 seconds. It never waits less than one second, even after a clean
  close, a `goodbye` of 0 ms or a `Retry-After` of 0, so a server that closes at once cannot make a tight loop. `goodbye.reconnect_after_ms`
  (with jitter) and the `Retry-After` of a refused session or handshake (seconds or a date, honored in full up to an hour) can only make the
  wait longer. Closing the stream ends a wait at once.
- **It tells you what it does**: every SDK reports a reconnect in its own messages, so a stream that cannot connect is never silent.

Delivery is at most once and there is no replay. After every reconnect the trading stream begins with new **snapshots** of orders and
positions: replace what you hold with a snapshot, do not merge it (a large state arrives in chunks that share a `seq`). Quotes have no
snapshots: the next quote replaces the last. Each order and position event carries a `seq` that rises by one for each account and stream,
so a `seq` that skips means you missed something: ask for new snapshots.

`StreamOptions.minReconnectDelay` (1 second) is the least wait, and `stableAfter` (30 seconds) the time a connection must stay up to start the back-off over. `.reconnecting` carries the `delay`, the `cause` and, when a session or a connection could not be opened, the `error` that was thrown. `resync()` (trading stream) asks for the snapshots again after a gap in `seq`.

The market and the trading stream of one client share a session: one session response holds a ticket for each endpoint, so the stream that connects first opens it and the other takes its own ticket from it when it asks within 10 seconds and the ticket has more than 10 seconds left. A session request that fails is not remembered, and there is one renewal per session.

After `access.changed` the stream goes on with the accounts that are left, and an account that comes back must be subscribed again. A subscription with no account left and no source is dropped.

### Close codes and refusals

| Close | Means | The stream |
|---|---|---|
| `4403` | access removed (a revoked token, a lost scope) | stops with an error, no retry |
| `4400` | protocol error | stops with an error, no retry |
| `4410` | idle: nothing subscribed, or no ping answered | reconnects while you have a subscription there; otherwise ends that endpoint (a new subscribe opens it again, unless it was the last one and the stream has ended) |
| `4409` | a newer connection of yours replaced this one | stops with an error (both endpoints, when one stream carries both), unless you ask to reconnect: two programs that share a token would otherwise replace each other for ever |
| any other (`1006`, `4401`, `4408`, `4429`, `4500`, `4503`, `4509`...) | the connection ended | reconnects with the back-off, new session |

A session the API refuses with any 4xx but 408 and 429 (a revoked token, a missing scope, streaming not enabled, no streamable account),
and a WebSocket handshake refused with such a 4xx, end the stream with that error: asking again gets the same answer. A 429, a 5xx, a
refused connection and a lost one are waited out and tried again. The one exception is a handshake refused with `401` (an expired or used
ticket): it gets one more try with a fresh session, a second `401` in a row ends the stream, and a connection that reached `hello` gives the
retry back.

A subscription the server refuses (an `error` in answer to a subscribe) ends the stream with that error when it leaves nothing to watch: no
accepted and no pending subscription. While another subscription is live, the refusal arrives as a message and the stream goes on. Either way the
error says which subscription was refused.

A `TradersPostStreamError` ends the stream for a connection that must not be retried (`4400`, `4403`), for `4409` (set `StreamOptions.reconnectWhenReplaced` to reconnect), and for a refused session or handshake. `4410` (idle) reconnects while something is subscribed; with nothing subscribed the sequence ends normally after `.ended(.idle)`, and `subscribe` then throws. When the server refuses a `subscribe` and no other subscription is accepted or waiting, the stream yields the `.message(.error)` and then fails with kind `.subscriptionRefused` (`subscription` says which); while another one is live, the refusal is only the message. A handshake the gateway refuses with an HTTP 4xx ends the stream except 408, 425 and 429, which are retried (a 401 is retried once, with a new session).

### Slow readers

Quotes are conflated by design: you get the latest quote of a symbol, not every tick (ticks of one symbol within about 16 ms arrive as the
latest, and `minIntervalMs` paces them further). Between the socket and your code there is a bounded queue of 1000 messages.
Orders, positions and snapshots are never dropped silently. A reader that stays far behind is handled by the server, which sends only the latest quote
of each symbol and, at a backlog of about 2 MiB, closes the socket with `4509`; the stream reconnects and the snapshots bring you up to date.

Events wait in a queue of `StreamOptions.queueLimit` (1000). When it is full the SDK takes no more from the connection until you catch up, so no message is dropped from the queue. On Apple platforms it stops reading the socket. On Linux, frames are still read and up to 10,000 more wait; past that the connection is closed with `4509`, and the stream connects again and recovers from the snapshots.

### Closing

Close the stream when you are done: it closes the sockets, ends every wait and releases its tasks or threads. Closing it twice
is safe. The SDK never writes a ticket or a token to an error message, a message or a log.

`await stream.close()` closes the connection, from anywhere; so does cancelling the task that reads it. Leaving the loop with `break` does not close it while you still hold the stream.

### Testing

Tests use the `StreamTransport` and `StreamClock` protocols: pass your own as `transport:` and `clock:`.

## Testing your code

Code that uses the SDK is tested without a network, at one of two levels:

- **Put a double in place of the client**, or of the one group of calls your code uses, and the test decides what each call answers.
- **Keep the real client and replace its transport**: a `URLProtocol` stub, handed to the client as its `session`. The SDK's own code (decoding, errors, `retryable`, `outcome_unknown`) then
  runs against the answers you script, and nothing leaves the process.

Whichever you use, a good test double never reaches the network (a test needs no real token: any non-empty string builds a client); answers the
calls the test scripted and fails on any other, so a test never reaches the network by accident; and can answer a call with a failure built the way the
SDK builds one (a status, a code, `retry after`, the `retryable` and `outcome_unknown` advice), so the code that handles a failure is tested too. The SDK never retries, so a scripted failure is one call: a test of your own retry counts the calls itself.

The easiest way to test code that uses the client is a `URLProtocol` stub, handed to the client as a session: nothing else changes.

```swift
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking // URLSession and URLProtocol are here on Linux
#endif
import TradersPost

final class StubProtocol: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let body = #"{"id":"1","name":"Stubbed Capital","status":"paid","timezone":"UTC","is_active":true}"#
        let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "application/json"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

let configuration = URLSessionConfiguration.ephemeral
configuration.protocolClasses = [StubProtocol.self]
let client = try TradersPostClient(token: "any", session: URLSession(configuration: configuration))
```

Or make your code depend on a protocol: `TradersPostClientProtocol` for the client, and one protocol for each group (`AccountResourceProtocol`, `StrategiesResourceProtocol`, ...), which the client's properties are typed as. Take the one group you use, and a test hands in a double:

```swift
func accountName(from resource: any AccountResourceProtocol) async throws -> String {
    try await resource.get().name
}

struct FakeAccount: AccountResourceProtocol {
    func get(options: RequestOptions) async throws -> AccountDetails { /* a model decoded from JSON */ }
}
```

`listAll` is built from `list`, so a double only makes `list`; to fake a `listAll` you call yourself, return `PagedItems(items: [...])` (or `PagedItems { cursor in ... }` for pages).

To build a `TradersPostError` in a double, use its public `init(kind:status:code:message:)`.

## Safe trading

- **Preview a write before you send it.** An operation that can be previewed has a `preview` twin that changes nothing and answers
  what the write would do (`previewEnable`, `previewCreate`, ...); see [Dry runs](#dry-runs).
- **Send your own idempotency key on every order you may repeat.** Every write carries an `Idempotency-Key`: a random one the client
  makes, or yours (`idempotencyKey: "signal-4711"`). The same key and the same request answer the first result and place nothing
  twice (the API keeps a key for 24 hours), so a program that restarts after an unknown outcome repeats the order with the key it
  used. A new call with a new key is a new order.
- **Decimal amounts (quantities, prices) are strings**, so nothing is rounded on the way; see [Decimals](#decimals).
- **Errors are `application/problem+json`** (RFC 9457) with a stable `code` (`error.code`): switch on it, never on
  the message.
- **Do not log webhook URLs or stream tickets.** The object you ask for holds the real value, and what your program logs is up to
  it. Anyone with a webhook URL can send signals to the strategy.
- **The SDK never retries a call.** It sends each call once; the `retryable` and `outcome_unknown` flags of an error are advice for you to act
  on, spelled as the language does (see [Retries and idempotency](#retries-and-idempotency)).

## Versioning

The SDK follows [semantic versioning](https://semver.org): a patch release never changes the API. While it is in preview (`0.x`) a
minor version may change the API, so pin the minor version you use; every release is listed in the releases of the repository.

The API it talks to is versioned in the path (`/v1`), and a new version of this SDK never changes what `/v1` does. `/v1` changes only
in ways that keep working code working: a new member in an answer and a new value of an enumeration are not breaking changes, so the SDK
reads them instead of failing.

An enum value this version does not know decodes to `.unrecognized("the_value")`, so a `switch` needs a `default`; a null where an enum is expected decodes to `.unrecognized("")`. `rawValue` gives the string back.

The version is in the User-Agent (`traderspost-swift/<version>`).

## Documentation

- [API reference and guides](https://docs.traderspost.io)
- [The `tp` command line](https://github.com/TradersPost/traderspost-cli), for the same API from a terminal

## Licence

Licensed under the [Apache License 2.0](LICENSE).

## About this repository

Most of it is generated by a pinned OpenAPI Generator from the API description and is rewritten on every sync: do not edit
generated files by hand, because a sync replaces them. It is kept in step with the API by pull requests from the TradersPost
team. Report a problem with this SDK by [opening an issue](../../issues); for the API or your account, contact TradersPost support. Security problems: see [SECURITY.md](SECURITY.md).
