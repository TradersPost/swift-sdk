import XCTest
import Foundation
@testable import TradersPost

final class LatchTests: XCTestCase {
    func testARaceThatEndedLeavesNothingOnTheLatch() async throws {
        let stop = Latch()

        for index in 0 ..< 1000 {
            let value = try await race({ index }, stop: stop)

            XCTAssertEqual(value, index)
        }

        XCTAssertEqual(stop.pendingCallbacks, 0)
    }

    func testARaceThatTheLatchEndsReturnsNil() async throws {
        let stop = Latch()
        let racing = Task { try await race({ try await Task.sleep(nanoseconds: 5_000_000_000); return 1 }, stop: stop) }

        try await Task.sleep(nanoseconds: 50_000_000)
        stop.raise()

        let value = try await racing.value

        XCTAssertNil(value)
        XCTAssertEqual(stop.pendingCallbacks, 0)
    }
}
