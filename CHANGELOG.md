# Changelog

What changed in this SDK, newest first.

## Unreleased

### 2026-12-22 (API description 0cbb87a8ad0e)

**Breaking changes**

- A request can send null to clear a setting: Nullable request fields now tell left out from null. Java: a setter given null sends null (in orders it is still left out), and your own ObjectMapper needs JsonNullableModule. Rust: these fields are Option<Option<T>>, so Some(x) becomes Some(Some(x)) and Some(None) clears. Swift: they are NullEncodable; literals still work, pass .encodeValue(x) for a variable or enum case and .encodeNull to clear.
- A cancelled write throws TradersPostError with its idempotency key: Cancelling a write that may have been sent now throws a TradersPostError (kind .connection, underlying CancellationError) with outcomeUnknown true and the idempotencyKey, not a CancellationError. A read is unchanged.
- Swift: a stream whose only subscription is refused ends with an error: When the server refuses a `subscribe` and no other subscription is accepted or waiting, the stream yields the error message and then throws with kind `.subscriptionRefused`. A `switch` over `TradersPostStreamError.Kind` needs the new case.

**New**

- The OAuth helpers add a dependency for SHA-256: Rust adds the `sha2` and `getrandom` crates; Swift adds `swift-crypto` on Linux, Windows and Android (Apple platforms use CryptoKit). They make the PKCE code challenge and its random verifier.
- Sign in with OAuth: the helpers for every step: Every SDK now has the OAuth authorization code flow with PKCE that the API supports: build the authorization request, read the redirect (state and issuer checked), trade the code for tokens, renew them, read the server's settings and register an app. Public apps and apps with a secret both work, scopes are typed, a refusal is an `OAuthError` with its code, status and wait, and every address must be `https`. The helpers need no token or client, and the SDK does not store or renew tokens for you.
- Positions have a current price; option positions and orders name their contract: A position now has `current_price`, null when the broker gives none. An option position has `underlying_symbol`, `strike_price`, `option_type` and `expiration_date`, and an option order and its legs add `underlying_symbol` and `strike_price`. All are null for anything that is not an option, and streamed orders and positions carry them too.
- Swift: the OAuth helpers take trusted certificates: `OAuthConfig(trustedCertificates:)` trusts a private certificate authority, as the client does. Apple platforms only; on Linux add the CA to the system store.
- Swift: stream messages can be encoded: The stream message types are `Codable` and `StreamMessage` is `Encodable`, so events can be logged or printed as JSON.
- Swift: a token provider for access tokens that change while the client lives: `TradersPostClient(tokenProvider:)` takes the place of `token:`: the client asks your closure before every request and streaming session. A provider that fails sends nothing and fails the call with a `.configuration` error. A stream that never connected ends with the error; a connected one asks again.

**Fixed**

- A short Retry-After no longer cuts the reconnect back-off short: A stream refused over and over with a `Retry-After` of a second or less reconnected every second. The wait the server asks for now only makes the back-off longer.
- A 409 idempotency_in_progress on a write is an unknown outcome: That answer does not say whether the first call was applied, so the error now reports outcome unknown and carries the key. Do not place the order again under a new key: with Retry-After, wait and repeat with the same key, otherwise read the state first.
- The reconnect notice of a stream carries what failed: When a session or a connection cannot be opened, the reconnect notice now has the error itself, not only a sentence: a token provider's own error is reachable through it.
- A huge or negative Retry-After is read safely: A `Retry-After` is read as at most ten years, so a hostile number can no longer overflow a duration or fail the call, and a negative value is no advice at all. The error still carries the wait for you to read.
- A short streaming session is not renewed in a loop: A session that lasts about three minutes or less is now renewed at half the time it has left, and never sooner than ten seconds, instead of at once and again after every answer.
- A slow reader no longer makes a live stream reconnect: Time spent waiting for your code to take a message no longer counts towards the silence timeout, so a reader that is behind for more than a minute keeps its connection.
- A body read that times out on Apple is a timeout: A connection that stalls while the body of a successful answer is read now raises the SDK's timeout (or connection) error on Apple platforms, as on Linux, not the system's own error.
- Swift: a write the API calls unknown is an unknown outcome on any status: `outcomeUnknown` is true when the answer to a write says `outcome_unknown: true`, on any status, a 422 or a 500 of a write that is not an order included. A preview (dry run) is never of unknown outcome.
- Swift: a cancel is never sent twice on Linux, and a repeated cursor ends a walk: Foundation on Linux sends a request with no body again when a reused connection closes before the answer, so one call could send a cancel or a close twice. One call is now one request: such a call ends with an unknown outcome at its timeout. `listAll` now ends when a page answers the cursor it was asked with, instead of asking for that page for ever.
- The token provider examples never send a spent refresh token again: They forget the refresh token before they send it and keep the new tokens in memory before they store them, so a failed refresh or store never revokes the sign-in.
- An unreadable answer to a write leaves its outcome unknown: A success answer to a write that cannot be read (an HTML page, cut off JSON) now says the outcome is unknown and keeps the idempotency key: read the state, or repeat the call with that key.

### 2026-12-21 (API description e01f41e68979)

**Breaking changes**

- A 500 on a write that is not an order is never outcome-unknown: `outcomeUnknown` is no longer true for a 500 that says `outcome_unknown` on a write other than an order or position write; only a 502, 503 or 504 can say so. Order and position writes stay unknown after any 5xx and a 408.
- User-Agent cannot be set in the headers of a call: `RequestOptions(headers:)` now refuses `User-Agent` like `Authorization`, `Content-Type`, `Accept` and `Idempotency-Key`, with an `.invalidArgument` error before anything is sent. Use `userAgentSuffix` of the client to add to it.

**New**

- Install the SDK from its package registry: The README and the documentation now install the SDK from its registry (`pip install traderspost`, `npm install @traderspost/sdk`, `composer require traderspost/sdk`, `gem install traderspost`, `cargo add traderspost`, a Maven dependency on `io.traderspost:traderspost-sdk`, `dotnet add package TradersPost`, and `go get` for Go), instead of from a checkout of the repository.
- Five runnable examples: quick start, dry run, another environment, two streams: `Examples/` holds a quick start, a dry-run order, a client for another environment, a stream of orders and positions and a stream of quotes, each a Swift package target that CI compiles. The example targets are now `QuickstartExample`, `DryRunOrderExample`, `AnotherEnvironmentExample`, `StreamOrdersExample` and `StreamQuotesExample`.
- A gateway URL with a path keeps it in front of the stream path: `gatewayURL: "https://proxy.example/tp"` now connects streams to `wss://proxy.example/tp/stream/...`, the way the path of `baseURL` is kept for requests, with no double slash for a trailing one. Before, a gateway URL with a path was refused.

**Fixed**

- The description says a preview takes no Idempotency-Key: The description of the `dry_run` parameter and of the `Idempotency-Key` header now say that a preview changes nothing and reserves no key, so there is no key to send with it. The behaviour of the API and the SDK methods is unchanged.
- A call with options or withResponse is no slower than one without: A call made with its own timeout or headers, or inside `withResponse`, reuses the client's decoder instead of building a new one, which made such a call about a third slower and cut concurrent throughput by a third.
- A 429 is always retryable, as in the other SDKs: A 429 on an order or position write that also says `outcome_unknown` is now `retryable` like every other 429: the API's rate limit refused the call before it did anything.
- The Swift SDK reads timestamps about nine times faster: Timestamps in answers and stream messages are read without a date formatter, so a list of 100 orders decodes in 1 ms instead of 8 ms and a large stream snapshot in a tenth of the time. A timestamp in any other form is read as before.
- A long stream no longer grows in memory with every frame: The stream kept a small record of every frame it had received until the connection closed, so a busy quote stream used more memory the longer it ran. Each frame is now released once it is handled.

### 2026-12-21 (API description 9b82f676c0e3)

**New**

- TradersPost Paper accounts stream quotes: A TradersPost Paper account now streams quotes like any other account: it is listed in the session's accounts with the quotes channel, and its quotes arrive tagged with its id. With the market scope a session opens even when no account carries orders or positions, with only the market endpoint. Orders and positions still need a broker account that streams.

**Fixed**

- A missing trading endpoint is explained: Asking for orders or positions when the session has no trading endpoint now says why: the token lacks the trading scope or no account carries orders and positions. It used to blame only the scope.
- The READMEs match the code: The README of each SDK is corrected where it described something the code no longer does: supported versions, error classes, streaming helpers and links to the documentation.
- The Swift SDK builds without warnings: The package, its tests and its examples compile with warnings treated as errors on Swift 6.0 and 6.1.

