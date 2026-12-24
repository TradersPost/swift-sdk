import XCTest
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
#if canImport(Glibc)
import Glibc
#else
import Darwin
#endif
import TradersPost

/// Answers the first request of a connection, then reads the next one and closes without a word; counts every request.
private final class DropsTheSecondRequest: @unchecked Sendable {
    let port: UInt16
    private let listener: Int32
    private let lock = NSLock()
    private var count = 0
    private var accepted = 0

    private var dropped = 0

    /// The connection the second request came on, from 1: the first one, or the client reused nothing and could send nothing again.
    var droppedConnection: Int {
        lock.lock()
        defer { lock.unlock() }

        return dropped
    }

    var received: Int {
        lock.lock()
        defer { lock.unlock() }

        return count
    }

    init() {
        #if canImport(Glibc)
        let descriptor = socket(AF_INET, Int32(SOCK_STREAM.rawValue), 0)
        #else
        let descriptor = socket(AF_INET, SOCK_STREAM, 0)
        #endif
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)

        withUnsafeMutablePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                _ = bind(descriptor, $0, length)
                _ = getsockname(descriptor, $0, &length)
            }
        }
        _ = listen(descriptor, 8)
        listener = descriptor
        port = UInt16(bigEndian: address.sin_port)

        Thread.detachNewThread { [self] in
            while true {
                let connection = accept(listener, nil, nil)
                if connection < 0 { return }
                lock.lock()
                accepted += 1
                let ordinal = accepted
                lock.unlock()
                Thread.detachNewThread { [self] in serve(connection, ordinal) }
            }
        }
    }

    private func serve(_ connection: Int32, _ ordinal: Int) {
        defer { close(connection) }

        while readRequest(connection) {
            lock.lock()
            count += 1
            let number = count
            if number == 2 { dropped = ordinal }
            lock.unlock()

            if number == 2 { return }

            let answer = "HTTP/1.1 500 Internal Server Error\r\nContent-Type: application/problem+json\r\nContent-Length: 2\r\n\r\n{}"
            _ = answer.withCString { send(connection, $0, strlen($0), 0) }
        }
    }

    private func readByte(_ connection: Int32) -> UInt8? {
        var byte: UInt8 = 0

        return recv(connection, &byte, 1, 0) == 1 ? byte : nil
    }

    private func readRequest(_ connection: Int32) -> Bool {
        var head: [UInt8] = []

        while !head.suffix(4).elementsEqual(Array("\r\n\r\n".utf8)) {
            guard let byte = readByte(connection) else { return false }
            head.append(byte)
        }

        let lines = String(decoding: head, as: UTF8.self).lowercased().components(separatedBy: "\r\n")
        let length = lines.first { $0.hasPrefix("content-length:") }.flatMap { Int($0.dropFirst(15).trimmingCharacters(in: .whitespaces)) } ?? 0

        for _ in 0..<length where readByte(connection) == nil {
            return false
        }

        return true
    }
}

final class OneRequestTests: XCTestCase {
    private let id = "00000000-0000-4000-8000-000000000001"

    private func assertSentOncePerCall(_ write: (TradersPostClient, RequestOptions?) async throws -> Void) async throws {
        let server = DropsTheSecondRequest()
        let client = try TradersPostClient(token: "t", baseURL: URL(string: "http://127.0.0.1:\(server.port)")!, timeout: 10)

        _ = try? await write(client, nil)
        let started = Date()

        do {
            try await write(client, nil)
            XCTFail("the second call was answered")
        } catch let error as TradersPostError {
            XCTAssertEqual(error.kind, .connection, "\(error)")
            XCTAssertTrue(error.outcomeUnknown, "\(error)")
            XCTAssertFalse(error.retryable, "\(error)")
        }

        // Told from the client's timeout of 10 seconds: the call does not wait for it.
        XCTAssertLessThan(Date().timeIntervalSince(started), 5, "seconds until the failure was reported")
        XCTAssertEqual(server.received, 2, "requests sent by two calls")
        XCTAssertEqual(server.droppedConnection, 1, "the second call reused the connection")
    }

    func testAnOrderOnAReusedConnectionThatDiesIsNotSentAgain() async throws {
        try await assertSentOncePerCall { _ = try await $0.orders.create(id: self.id, body: CreateOrderInput(symbol: "AAPL", side: .buy, orderType: .market), options: $1) }
    }

    func testACancelOnAReusedConnectionThatDiesIsNotSentAgain() async throws {
        try await assertSentOncePerCall { _ = try await $0.orders.cancel(id: self.id, orderId: "order-1", options: $1) }
    }

    func testAWalkEndsOnACursorThatRepeats() async throws {
        let items = PagedItems<Int> { cursor in
            // Every page answers the same cursor: asked again, it would be asked for ever. A third request fails the walk.
            if cursor == nil { return (items: [1], next: "again") }

            return (items: [2], next: "again")
        }

        var seen: [Int] = []
        for try await item in items where seen.count < 5 {
            seen.append(item)
            if seen.count == 4 { break }
        }

        XCTAssertEqual(seen, [1, 2])
    }
}
