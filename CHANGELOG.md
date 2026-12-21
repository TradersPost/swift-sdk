# Changelog

What changed in this SDK, newest first.

## Unreleased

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

