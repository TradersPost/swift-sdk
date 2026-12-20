import Foundation

/// The items of every page of a list, as an `AsyncSequence`: `for try await strategy in client.strategies.listAll(owned: true)`.
/// A page is requested only when the loop has used the one before it, so a loop that ends early stops requesting.
public struct PagedItems<Item: Sendable>: AsyncSequence, Sendable {
    public typealias Element = Item

    public typealias Fetch = @Sendable (String?) async throws -> (items: [Item], next: String?)

    private let fetch: Fetch

    /// A sequence over the pages `fetch` answers: it is called with `nil` for the first page and with each cursor after it (`next`
    /// is the cursor of the following page, nil on the last).
    public init(fetch: @escaping Fetch) {
        self.fetch = fetch
    }

    /// A sequence over items you already have, for a test double of `listAll`.
    public init(items: [Item]) {
        self.fetch = { _ in (items, nil) }
    }

    public func makeAsyncIterator() -> Iterator {
        Iterator(fetch: fetch)
    }

    /// Every item, in order: requests all the pages.
    public func collect() async throws -> [Item] {
        var items: [Item] = []

        for try await item in self {
            items.append(item)
        }

        return items
    }

    public struct Iterator: AsyncIteratorProtocol {
        private let fetch: Fetch
        private var buffer: [Item] = []
        private var index = 0
        private var cursor: String?
        private var finished = false

        fileprivate init(fetch: @escaping Fetch) {
            self.fetch = fetch
        }

        public mutating func next() async throws -> Item? {
            while index >= buffer.count {
                if finished {
                    return nil
                }

                let page = try await fetch(cursor)
                buffer = page.items
                index = 0
                cursor = page.next
                finished = cursor == nil
            }

            defer { index += 1 }

            return buffer[index]
        }
    }
}
