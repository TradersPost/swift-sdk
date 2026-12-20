# TradersPost Swift SDK

The Swift client for the [TradersPost API](https://docs.traderspost.io), generated from the API's OpenAPI description. Use it to
read and change your account, strategies, subscriptions, orders and positions from Swift code.

| | |
|---|---|
| Package | Swift Package Manager (product and module `TradersPost`) |
| Requires | Swift 6.0 or newer (tools 6.0); macOS 10.15, iOS 13 or newer, or Linux. Built and tested with Swift 6.0 on Linux. |
| API | `https://api.traderspost.io`, version 1 (`/v1`) |
| Status | **Preview.** Not published to the Swift Package Index yet. |

## Install

Add the repository as a Swift Package Manager dependency:

```swift
.package(url: "https://github.com/TradersPost/traderspost-swift", from: "0.1.0")
```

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
    baseURL: nil,                          // default: TRADERSPOST_BASE_URL, else https://api.traderspost.io
    timeout: 30,                           // seconds a request may wait for the API
    maxRetries: 2,                         // 0 turns retries off
    session: nil,                          // your own URLSession (proxy, pinning, tests)
    userAgentSuffix: "my-app/2.0",         // added to traderspost-swift/<version>
    trustedCertificates: nil,              // a private CA: try TrustedCertificates(contentsOf:)
    gatewayURL: nil,                       // streams only: a gateway to connect to (default: TRADERSPOST_GATEWAY_URL)
    responseObserver: { info in print(info.status, info.requestId ?? "") } // every answer, for logs
)
```

| Option | Default | |
|---|---|---|
| `token` | `TRADERSPOST_TOKEN` | A client with neither throws a `TradersPostError` of kind `.configuration` when it is made: it never sends an empty token. |
| `baseURL` | `TRADERSPOST_BASE_URL`, else `https://api.traderspost.io` | Point the client at a local or staging API with the environment variable, so the same code cannot reach production by accident. A value that is not a URL throws a `.configuration` error. Production is the default only when nothing is set. |
| `timeout` | `30` | Seconds, per request. |
| `maxRetries` | `2` | See "Retries and idempotency". |
| `session` | its own `URLSession` | A session you pass is yours to configure and invalidate; the client invalidates the one it made when it is released. |
| `userAgentSuffix` | none | |
| `gatewayURL` | `TRADERSPOST_GATEWAY_URL` | Streams only: connect to this gateway (`wss://relay.internal:8443`) instead of the address a session names; its scheme, host and port replace the session's, the path is kept, `http`/`https` mean `ws`/`wss`. A value with a path, query or credentials throws a configuration error. |
| `trustedCertificates` | none | Certificate authorities to trust besides the system's, for requests and `client.stream`. Apple platforms for requests (on Linux add the CA to the system store); `NIOStreamTransport(trustedCertificates:)` takes it on Linux. |
| `responseObserver` | none | Called with a `ResponseInfo` (`status`, lowercased `headers`, `requestId`, `idempotentReplayed`) for every answer, success or not, so a successful call's request id or an idempotent replay can be logged. |

`TradersPostClient` is `Sendable`: make one and share it between tasks. There is nothing to close.

## The client

One property per group of the API (`account`, `strategies`, `orders`, `connectionAccounts`, ...) with one method per operation, named for what it does:

```swift
let account = try await client.account.get()
let strategy = try await client.strategies.get(id: id)
let order = try await client.orders.create(id: connectionAccountId, body: CreateOrderInput(symbol: "AAPL", side: .buy, quantity: "10", orderType: .market))
let enabled = try await client.strategies.enable(id: id)
```

Requests and responses are the models of the module (`AccountDetails`, `StrategyList`, ...). Decimal amounts (quantities, prices) are strings, so nothing is rounded on the way. The generated `*API` classes and `ErrorResponse` are internal to the package: use the client.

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

A list method answers one page: `data` holds the items and `pagination.nextCursor` the cursor of the next page. To walk every page without handling cursors, use the `listAll` form of a list method. It answers a `PagedItems<Item>`, an `AsyncSequence` of the items that requests a page only when the loop reaches it, so you can stop early:

```swift
for try await strategy in client.strategies.listAll(owned: true, limit: 100) {
    print(strategy.name)
}

let everyStrategy = try await client.strategies.listAll().collect() // [Strategy]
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

Every call throws one type, `TradersPostError`. `kind` says what went wrong, and `status`, `code`, `message`, `problem`, `requestId`, `retryAfter` and `headers` carry what the API answered:

```swift
do {
    _ = try await client.strategies.get(id: id)
} catch let error as TradersPostError {
    switch error.kind {
    case .authentication:  print("the token is not valid")                    // 401
    case .permission:      print("the token cannot do this")                  // 403, or 402 when the plan does not include it
    case .notFound:        print("no such strategy")                          // 404
    case .conflict:        print("conflicts with the current state")          // 409
    case .validation:      print(error.fieldErrors.map { "\($0.field): \($0.message)" }) // 422
    case .rateLimited:     print("wait \(error.retryAfter ?? 1) seconds")     // 429
    case .server:          print("the API failed", error.requestId ?? "")     // 5xx
    case .connection:      print("no answer", error.isTimeout)                // no response at all
    default:               print(error)
    }
}
```

`code` is the API's stable problem code (`not_found`, `validation_failed`, `rate_limited`, ...), and `requestId` is what to quote to TradersPost support. The message is the problem's `detail`; for an error answer that is not a problem (a proxy's HTML page) it is `HTTP <status>` and the first 300 characters of the body. When an answer cannot be read, the kind is `.decoding` and the message names where (`data[2].side: ...`) while `underlying` is the `DecodingError`. Headers are never in the message. `isRetryable` says whether the same call can succeed when sent again. Cancelling the task throws `CancellationError`, not a `TradersPostError`.

## Retries and idempotency

Every write (`POST`, `PUT`, `PATCH`, `DELETE`) is sent with an `Idempotency-Key`: a random UUID, or the one you pass as `idempotencyKey:`. The same key is sent again on every retry of the call. The client retries up to `maxRetries` times, with exponential backoff and jitter and honoring `Retry-After` (at most 30 seconds). It never retries a 4xx other than 429.

A missed order is better than a duplicate one, so a **write** is retried only when it cannot have been done: after a 429, after a 503 that carries `Retry-After` (and does not say `outcome_unknown` or `Idempotency-Key-Kept: true`), and after a connection that failed before anything was sent (refused, DNS, TLS handshake). A write is never retried after a bare 502, a 503 without `Retry-After`, a 504 or a timeout: read the state, then decide. A **read** is retried after a 429, 502, 503 or 504 and after any connection failure. What reaches a broker is held to a stricter rule still: placing an order, changing an order, closing a position or all positions, and the previews of them are retried only after a 429 (the API's own limit; nothing reached the broker) and after a connection that failed before anything was sent. They are never retried after a 502, a 503 (even with `Retry-After`), a 504, a timeout, a lost connection or `outcome_unknown`. `TradersPostError.isRetryable`, `isSafeToRetryWrite` and `isSafeToRetryBrokerOrder` tell which is which.

An order is never created twice: pass your own `idempotencyKey:` when you may call from more than one place.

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
    func get() async throws -> AccountDetails { /* a model decoded from JSON */ }
}
```

`listAll` is built from `list`, so a double only makes `list`; to fake a `listAll` you call yourself, return `PagedItems(items: [...])` (or `PagedItems { cursor in ... }` for pages).

To build a `TradersPostError` in a double, use its public `init(kind:status:code:message:)`.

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
- Leaving the loop (`break`, cancelling the task) closes the connection; `await stream.close()` does it from anywhere and is safe to call twice. `await stream.add(.quotes(["TSLA"]))` subscribes while connected.
- A message of a type the SDK does not know, or cannot read, is `.message(.unknown(...))` with the JSON kept, never an error. Enums are open: a new value arrives as `.unrecognized("value")`.
- The stream reconnects with a back-off and jitter, honouring `goodbye.reconnect_after_ms` and `Retry-After`, with a new session each time, and subscribes again. It ends with a `TradersPostStreamError` for a connection that must not be retried (`4400`, `4403`), for `4409` (replaced by another connection of yours; set `StreamOptions.reconnectWhenReplaced` to reconnect), and ends normally after `.ended(.idle)` (`4410`).
- Events wait in a queue of `StreamOptions.queueLimit` (1000). When it is full the SDK stops reading the socket until you catch up, so no message is lost and memory is bounded; a consumer that stays away is cut off by the server and recovered from the snapshots after the reconnect.
- The ticket is never in a log line or an error message.

On Apple platforms the stream uses `URLSessionWebSocketTask`. Foundation on Linux has no working WebSocket, so on Linux add the `TradersPostNIO` product (SwiftNIO and WebSocketKit; the core package has no dependencies) and pass its transport:

```swift
import TradersPost
import TradersPostNIO

let stream = client.stream(.market, subscriptions: [.quotes(["AAPL"])], transport: NIOStreamTransport())
```

Tests use the `StreamTransport` and `StreamClock` protocols: pass your own as `transport:` and `clock:`.

## Safe trading

- Preview a write before you send it: `previewEnable`, `previewCreate`, ... change nothing.
- Writes carry an `Idempotency-Key`, and retries reuse it: the same key and request answers the first result and places nothing twice.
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
