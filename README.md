# TradersPost Swift SDK

The Swift client for the [TradersPost API](https://docs.traderspost.io), generated from the API's OpenAPI description. Use it to
read and change your account, strategies, subscriptions, orders and positions from Swift code.

| | |
|---|---|
| Package | Swift Package Manager (product and module `TradersPost`) |
| Requires | Swift 6.0 or newer (tools 6.0); macOS 12, iOS 15, tvOS 15, watchOS 8 or newer, or Linux. Built and tested with Swift 6.0 and 6.1 on Linux, and on macOS. |
| API | `https://api.traderspost.io`, version 1 (`/v1`) |
| Status | **Preview.** Not published to the Swift Package Index yet. |

## Install

Add the repository as a Swift Package Manager dependency:

```swift
.package(url: "https://github.com/TradersPost/traderspost-swift", from: "0.1.0")
```

Then add the one library product to your target: `.product(name: "TradersPost", package: "traderspost-swift")`, and `import TradersPost`. It is the only product: Linux streaming needs nothing more.

If you depend on a checkout by path (`.package(path: "../traderspost-swift")`), SwiftPM names the package after the directory, so the directory must be called `traderspost-swift` (or give the product's package name explicitly: `.product(name: "TradersPost", package: "<the directory name>")`).

## Authentication

Every call sends `Authorization: Bearer <token>`. A token is one of:

- a **personal API token**, made in your account settings, for your own account;
- an **OAuth access token**, which a trader's approval gives your app, for the accounts that approved it.

A token acts for one account and carries the scopes it was given. Live trading needs `write:trading:live`; the default scopes
cover reading, configuration and paper trading. Keep tokens out of source control: read them from the environment.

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

## Configuration

```swift
let client = try TradersPostClient(
    token: "...",                          // default: the TRADERSPOST_TOKEN environment variable
    baseURL: nil,                          // default: https://api.traderspost.io
    timeout: 30,                           // seconds a request may wait for the API
    session: nil,                          // your own URLSession (proxy, pinning, tests)
    userAgentSuffix: "my-app/2.0",         // added to traderspost-swift/<version>
    trustedCertificates: nil,              // a private CA: try TrustedCertificates(contentsOf:)
    gatewayURL: nil,                       // streams only: a gateway to connect to (default: the address the session names)
    responseObserver: { info in print(info.status, info.requestId ?? "") } // every answer, for logs
)
```

| Option | Default | |
|---|---|---|
| `token` | `TRADERSPOST_TOKEN` | A client with neither throws a `TradersPostError` of kind `.configuration` when it is made: it never sends an empty token. |
| `baseURL` | `https://api.traderspost.io` | Point the client at a local or staging API with this option. The environment is never read for it: only `TRADERSPOST_TOKEN` is, so a variable in a shell cannot move the client off production unseen. |
| `timeout` | `30` | Seconds a request may go without the API answering, for the headers and for the body: a body that stalls after the headers is cut and throws a `.connection` error with `isTimeout`. |
| `session` | its own `URLSession` | A session you pass is yours to configure and invalidate; the client invalidates the one it made when it is released. |
| `userAgentSuffix` | none | |
| `gatewayURL` | the address the session names | Streams only (never read from the environment): connect to this gateway (`wss://relay.internal:8443`) instead of the address a session names; its scheme, host and port replace the session's, the path is kept, `http`/`https` mean `ws`/`wss`. A value with a path, query or credentials throws a configuration error. |
| `trustedCertificates` | none | Certificate authorities to trust besides the system's, for requests and `client.stream`. Apple platforms for requests (on Linux add the CA to the system store); `client.stream` takes it on Linux too. Not together with `session:` (a session is yours: give it `TrustedCertificates.sessionDelegate()`). |
| `responseObserver` | none | Called with a `ResponseInfo` (`status`, lowercased `headers`, `requestId`, `idempotentReplayed`) for every answer, success or not, so a successful call's request id or an idempotent replay can be logged. |

`TradersPostClient` is `Sendable`: make one and share it between tasks. There is nothing to close.

### Another environment (development and testing)

Production is the default: with no configuration a client talks to `https://api.traderspost.io` and streams connect where the session says. The plain initializer reads only `TRADERSPOST_TOKEN`; it never reads `TRADERSPOST_BASE_URL` or `TRADERSPOST_GATEWAY_URL` (a stray variable must not send a real token to another server). A developer points it elsewhere in one of three explicit ways:

1. **Options:** `baseURL:` (the API) and `gatewayURL:` (the stream gateway).
2. **The opt-in `TradersPostClient.fromEnvironment()`**, which reads `TRADERSPOST_TOKEN`, `TRADERSPOST_BASE_URL` and `TRADERSPOST_GATEWAY_URL` and nothing else. An argument you pass wins over its variable, and an empty variable counts as unset. It is for development, tests and the CI of your own app; an app that serves customers uses `TradersPostClient(token:)`.
3. **A private certificate authority** with `trustedCertificates:` for a dev stack with its own CA (see below).

```swift
// 1. Options.
let staging = try TradersPostClient(token: "test-token", baseURL: URL(string: "https://api.staging.example.com")!, gatewayURL: "wss://stream.staging.example.com")

// 2. The opt-in helper: an argument after it wins over the variable.
let fromEnvironment = try TradersPostClient.fromEnvironment(timeout: 10)
```

A private CA: pass `trustedCertificates: try TrustedCertificates(contentsOf: url)` (PEM or DER). It is added to the system's roots, never instead of them, and the host name is still checked. Requests: Apple platforms only (Foundation on Linux has no hook for a trust anchor, so the client throws a `.configuration` error there: add the CA to the system store). Streams: Apple platforms with the default transport, and on Linux with the default `NIOStreamTransport`; the test suite runs a TLS gateway signed by a throwaway CA to prove it.

## The client

One property per group of the API (`account`, `strategies`, `orders`, `connectionAccounts`, ...) with one method per operation, named for what it does:

```swift
let account = try await client.account.get()
let strategy = try await client.strategies.get(id: id)
let order = try await client.orders.create(id: connectionAccountId, body: CreateOrderInput(symbol: "AAPL", side: .buy, quantity: "10", orderType: .market))
let enabled = try await client.strategies.enable(id: id)
```

Requests and responses are the models of the module (`AccountDetails`, `StrategyList`, ...). Decimal amounts (quantities, prices) are strings in the answers, so nothing is rounded on the way in. A request takes a `Decimal` wherever it takes a decimal string, through `with(_:_:)`; it is sent as its exact plain decimal string, never in scientific notation and never through a `Double` (`0.1 + 0.2` as `Decimal` is `"0.3"`, `1E30` is `"1000000000000000000000000000000"`, a negative zero is `"0"`). `Decimal(plain: answer.price)` reads an answer back (`nil` when it is not a plain decimal).

```swift
let order = CreateOrderInput(symbol: "AAPL", side: .buy, orderType: .limit)
    .with(\.quantity, Decimal(10))
    .with(\.limitPrice, Decimal(string: "189.10")!)
```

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

An enum the API grows is not a failure: a value this version does not know decodes to `.unrecognized("the_value")` (and a null where an enum is expected to `.unrecognized("")`), so `switch` needs a `default`. `rawValue` gives the string back.

To get the answer's status and headers along with one call's value (its `requestId`, whether an idempotency key was `idempotentReplayed`), wrap the call:

```swift
let (order, response) = try await client.withResponse { try await client.orders.create(id: id, body: body) }
print(response.requestId ?? "", response.idempotentReplayed)
```

The response is the last answer of the call. `responseObserver` sees every answer of every call.

## Pagination

A list method answers one page: `data` holds the items and `pagination.nextCursor` the cursor of the next page. To walk every page without handling cursors, use the `listAll` form of a list method. It answers a `PagedItems<Item>`, an `AsyncSequence` of the items that requests a page only when the loop reaches it, so you can stop early. There is no helper that collects every page into an array: each page is one request, so you decide how many to make:

```swift
for try await strategy in client.strategies.listAll(owned: true, limit: 100) {
    print(strategy.name)
}
```

## Dry runs

A call that changes something and can be previewed comes as two methods: `enable` does it and answers what was written, `previewEnable` sends it as a dry run, changes nothing, and answers what it would do:

```swift
let preview = try await client.strategies.previewEnable(id: id)
print(preview.wouldChange.map(\.name))

let enabled = try await client.strategies.enable(id: id)
```

A preview takes the same arguments as the write, minus the idempotency key (a dry run reserves none).

## Errors

Every call throws one type, `TradersPostError`. `kind` says what went wrong, and `status`, `code`, `message`, `problem`, `rawBody`, `requestId`, `retryAfter` (from `Retry-After`, seconds or an HTTP date), `headers` (all of them) and `idempotencyKey` (the one a failed write was sent with) carry what the API answered:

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

`code` is the API's stable problem code (`not_found`, `validation_failed`, `rate_limited`, ...), and `requestId` is what to quote to TradersPost support. The message is the problem's `detail`; for an error answer that is not a problem (a proxy's HTML page) it is `HTTP <status>` and the first 300 characters of the body. When an answer cannot be read, the kind is `.decoding` and the message names where (`data[2].side: ...`) while `underlying` is the `DecodingError`. Headers are never in the message. `retryable` is advice on whether sending the same call again is safe; the SDK itself never retries (see "Retries and idempotency"). Cancelling the task throws `CancellationError`, not a `TradersPostError`.

## Retries and idempotency

**The SDK never retries a call: handle a failure yourself.** It sends each call once, with no repeat, no backoff and no waiting for a `Retry-After`; the error carries what you need to decide (`status`, `headers`, `problem`, `rawBody`, `requestId`, `retryAfter`, `idempotencyKey`, and the advice `retryable`). There is no `maxRetries` option.

Every write (`POST`, `PUT`, `PATCH`, `DELETE`) is sent with an `Idempotency-Key`: a random UUID, or the one you pass as `idempotencyKey:`. It is on the error as `error.idempotencyKey`. A write sent again with the same key and the same request answers the first result and does nothing twice. A missed order is better than a duplicate one, so repeat a write only where `retryable` is `true`, or with the same key:

```swift
do {
    _ = try await client.orders.create(id: connectionAccountId, body: body)
} catch let error as TradersPostError where error.kind == .rateLimited {
    // The API says how long to wait; the SDK did not wait for you.
    try await Task.sleep(nanoseconds: UInt64((error.retryAfter ?? 1) * 1_000_000_000))

    // The same request with the same key: the answer to the first call if it was applied, never a second order.
    _ = try await client.orders.create(id: connectionAccountId, body: body, idempotencyKey: error.idempotencyKey)
}
```

`error.retryable` is **advice only**. It is `true` when sending the **same call** again is safe: a read that was refused with a 429, 502, 503 or 504 or got no answer (a timeout too); and a write only where nothing can have been applied: a 429, a 503 with `Retry-After` that does not say `outcome_unknown` or `Idempotency-Key-Kept: true`, and a connection that failed before anything was sent (refused, DNS, TLS handshake). What reaches a broker (placing, changing or cancelling an order or all of them, closing a position or all positions, and the previews of them) is held to a stricter rule: only a 429 or a connection that failed before anything was sent, never a 503. It is `false` for a write after a bare 502, 503 or 504, a timeout, a lost connection or a body that stalled after the headers (it may have been applied: read the state, then decide), and for every other 4xx.

`error.outcomeUnknown` is true only for a **write** that may have been applied, with no definitive answer: a timeout, a lost connection or a stalled body after the request was sent, a 408, a bare 502, 503 or 504 (a 503 without `Retry-After`, or one that says `outcome_unknown` or `Idempotency-Key-Kept: true`). For a write that reaches a broker (placing, changing or cancelling an order or all of them, closing a position or all positions) it is true for **any** 5xx and for a 408, whatever `Retry-After` or the body say, and `retryable` is then false. It is never true for a read, for a 4xx other than 408, or for a failure before the request was sent, and never together with `retryable`. When `outcomeUnknown` is true the call may have been applied: read the state, or repeat it with the same idempotency key; never repeat it with a new key. `kind` is `.badRequest` for 400, `.authentication` 401, `.paymentRequired` 402, `.permission` 403, `.notFound` 404, `.conflict` 409, `.validation` 422, `.rateLimited` 429, `.server` for 5xx and `.other` for any other status (405, 410, 413, ...), which keeps its `status`; `.connection` and `.timeout` mean no answer, and `.configuration` and `.invalidArgument` are errors of your own code that nothing was sent for.

Pass your own `idempotencyKey:` when you may call from more than one place.

```swift
let order = try await client.orders.create(id: connectionAccountId, body: body, idempotencyKey: "signal-4711")
```

## Testing your code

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
    func get(options: RequestOptions?) async throws -> AccountDetails { /* a model decoded from JSON */ }
}
```

`listAll` is built from `list`, so a double only makes `list`; to fake a `listAll` you call yourself, return `PagedItems(items: [...])` (or `PagedItems { cursor in ... }` for pages).

To build a `TradersPostError` in a double, use its public `init(kind:status:code:message:)`.

## Options of one call

Every operation takes a `RequestOptions` as its last argument, after its own arguments (and after `idempotencyKey:` of a write). It is optional, and a call without it is unchanged.

```swift
let order = try await client.orders.create(
    id: connectionAccountId,
    body: body,
    options: RequestOptions(
        timeout: 5,                          // this call's deadline in seconds, for the headers and the body
        idempotencyKey: "signal-4711",       // a write only; the `idempotencyKey:` argument wins when both are given
        headers: ["X-Trace-Id": traceId],    // extra headers; never Authorization, Content-Type, Accept or Idempotency-Key
        onResponse: { info in print(info.status, info.requestId ?? "") }
    )
)
```

`timeout` replaces the client's for that call. `idempotencyKey` on a read or a dry run, and a header the client owns, throw a `TradersPostError` of kind `.invalidArgument` before anything is sent: they are never silently ignored. There is no retry option: the SDK never retries. To cancel a call, cancel the task that runs it: the call then throws `CancellationError`.

## Streaming

`client.stream(_:subscriptions:)` opens a live WebSocket stream of quotes, orders and positions and gives it to you as an `AsyncSequence` of `StreamEvent`. It opens a session, connects, subscribes, keeps the connection alive, renews its ticket before it ends and reconnects after a failure, so the loop below is all there is to write:

```swift
import TradersPost

let client = try TradersPostClient()
let stream = client.stream(.market, subscriptions: [.quotes(["AAPL", "MSFT"])])

for try await event in stream {
    switch event {
    case let .message(.quote(quote)):
        print(quote.quote.symbol, quote.quote.last ?? "-")
    case let .message(.unknown(message)):
        print("a message this version does not know:", message.type ?? "?")
    case let .reconnecting(reconnect):
        print("reconnecting in", reconnect.delay, "seconds")
    default:
        break
    }
}
```

- Use `.trading` with `.orders()`, `.positions()` or `.ordersAndPositions()` for order and position updates. Prices and quantities are strings, like everywhere in the SDK.
- A TradersPost Paper account is an account like any other that streams quotes, not orders or positions: those need a broker account that streams (a broker's own paper account works), or REST polling of `client.orders` and `client.positions`. A token with only a Paper account gets a market-only session: its `accounts` lists the Paper account with `channels == [.quotes]`, and there is no trading endpoint. `.quotes(["AAPL"])` (accounts `.all`) or `.quotes(["AAPL"], accounts: .only([paperAccountId]))` delivers quotes tagged with the Paper account's `connectionAccountId`. `sources` remain available to name TradersPost's own feeds (`massive`, `traderspost`; `hello.sources` lists them), as in `.quotes(["AAPL"], sources: ["massive"])`; a quote from a source has `quote.source.source` set and no `connectionAccountId`.
- `.trading` on a session with no trading endpoint (the token lacks `stream:trading`, or none of its accounts carries orders and positions: TradersPost Paper carries quotes only) fails at once with `TradersPostStreamError.kind == .noScope` and a message that says which; it does not connect or retry. Poll `client.orders` and `client.positions`, or stream a broker's own paper account. Naming a Paper account for orders or positions is refused by the gateway as `insufficient_scope`. `422 no_streamable_accounts` now only means a token with just `stream:trading` and no account that streams orders or positions (`TradersPostStreamError.code`).
- Leaving the loop (`break`, cancelling the task) closes the connection; `await stream.close()` does it from anywhere and is safe to call twice. `await stream.add(.quotes(["TSLA"]))` (or `subscribe`) subscribes while connected, `unsubscribe(_:)` and `update(_:_:)` take the handle it returned, and `resync()` (trading stream) asks for the snapshots again after a gap in `seq`.
- A message of a type the SDK does not know, or cannot read, is `.message(.unknown(...))` with the JSON kept, never an error. Enums are open: a new value arrives as `.unrecognized("value")`.
- The stream reconnects with an exponential back-off and jitter, never sooner than `StreamOptions.minReconnectDelay` (1 second, also after a clean close or a connection that closes at once), honouring `goodbye.reconnect_after_ms` and `Retry-After` (up to an hour), with a new session each time (one session opened per reconnect, and one renewal per session), and subscribes again. Only a connection that stayed up for `stableAfter` (30 seconds) starts the back-off over. It stops for good, without asking the API again, on a 401, 403 or 422 when opening the session, a handshake the gateway refuses with an HTTP 4xx (any but 408, 425 and 429, which are retried; a 401 is retried once, with a new session, and a second one in a row ends the stream; the count starts over after a connection that reached `hello`), `4403` and, unless `reconnectWhenReplaced` is set, `4409`. It ends with a `TradersPostStreamError` for a connection that must not be retried (`4400`, `4403`), for `4409` (replaced by another connection of yours; set `StreamOptions.reconnectWhenReplaced` to reconnect), and ends normally after `.ended(.idle)` (`4410`).
- Events wait in a queue of `StreamOptions.queueLimit` (1000). When it is full the SDK stops reading the socket until you catch up, so no message is lost and memory is bounded; a consumer that stays away is cut off by the server and recovered from the snapshots after the reconnect.
- The ticket is never in a log line or an error message.
- The market and the trading stream of one client share a session: one session response holds a ticket for each endpoint, so the stream that connects first opens it and the other takes its own ticket from it when it asks within 10 seconds and the ticket has more than 10 seconds left. A ticket is used once: a reconnect always opens a new session, and a session request that fails is not remembered.

On Apple platforms the stream uses `URLSessionWebSocketTask`. Foundation on Linux has no working WebSocket, so there the stream uses `NIOStreamTransport`, built on SwiftNIO and WebSocketKit. It is the default of `client.stream`: nothing to add or import, and the package's dependencies on SwiftNIO are built on Linux only.

Tests use the `StreamTransport` and `StreamClock` protocols: pass your own as `transport:` and `clock:`.

## Safe trading

- Preview a write before you send it: `previewEnable`, `previewCreate`, ... change nothing.
- Writes carry an `Idempotency-Key`, and a repeat that reuses it (`error.idempotencyKey`) is safe: the same key and request answers the first result and places nothing twice.
- Decimal amounts (quantities, prices) are **strings**, so nothing is rounded on the way.
- Errors are `application/problem+json` (RFC 9457) with a stable `code`.

## Versioning

The SDK follows [semantic versioning](https://semver.org). Before 1.0 a minor version may change the API of the SDK; the API it talks to is `/v1`, which only changes in ways that keep working code working. The version is in the User-Agent (`traderspost-swift/<version>`).

## Documentation

- [API reference and guides](https://docs.traderspost.io)
- [The `tp` command line](https://github.com/TradersPost/traderspost-cli), for the same API from a terminal

## Licence

Licensed under the [Apache License 2.0](LICENSE).

## About this repository

Most of it is generated by a pinned OpenAPI Generator from the API description and is rewritten on every sync: do not edit
generated files by hand, because a sync replaces them. It is kept in step with the API by pull requests from the TradersPost
team. Report a problem with this SDK by [opening an issue](../../issues); for the API or your account, contact TradersPost support. Security problems: see [SECURITY.md](SECURITY.md).
