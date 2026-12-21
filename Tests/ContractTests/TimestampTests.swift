import XCTest
import Foundation
@testable import TradersPost

final class TimestampTests: XCTestCase {
    /// The formatter the generated code decodes dates with: what a timestamp means is what it says.
    private let formatter = OpenISO8601DateFormatter()

    func testItReadsWhatTheDateFormatterReads() {
        let texts = [
            "2026-05-01T14:30:00Z",
            "2026-05-01T14:30:00.123Z",
            "2026-05-01T14:30:00.123456Z",
            "2026-05-01T14:30:00.5-04:00",
            "2026-05-01T14:30:00+05:30",
            "2024-02-29T23:59:59.999Z",
            "1969-12-31T23:59:59Z",
            "1970-01-01T00:00:00Z",
            "2000-02-29T00:00:00Z",
            "2262-04-11T23:47:16.854Z",
        ]

        for text in texts {
            let fast = Timestamp.parse(text)
            let slow = formatter.date(from: text)

            XCTAssertNotNil(fast, text)
            XCTAssertNotNil(slow, text)
            XCTAssertEqual(fast!.timeIntervalSince1970, slow!.timeIntervalSince1970, accuracy: 0.001, text)
        }
    }

    func testItLeavesWhatItDoesNotReadToTheDateFormatter() {
        let texts = [
            "2026-05-01",
            "2026-05-01T14:30Z",
            "2023-02-29T00:00:00Z",
            "2026-13-01T00:00:00Z",
            "2026-05-01T24:00:00Z",
            "2026-05-01T14:30:00",
            "2026-05-01T14:30:00.Z",
            "2026-05-01T14:30:00Zjunk",
            "2026-05-01 14:30:00Z",
            "not a date",
            "",
        ]

        for text in texts {
            XCTAssertNil(Timestamp.parse(text), text)
        }
    }

    func testACallWithOptionsSharesTheCodecOfTheClient() {
        let box = SessionBox(nil)
        let base = ClientConfiguration(baseURL: "https://api.traderspost.io", token: "t", userAgent: "ua", timeout: 30, box: box, observer: nil)

        let one = base.derived(timeout: 5, headers: ["X-One": "1"], extra: nil)
        let two = one.derived(timeout: nil, headers: [:], extra: nil)

        XCTAssertTrue(one.codableHelper === base.codableHelper)
        XCTAssertTrue(two.codableHelper === base.codableHelper)
        XCTAssertEqual(one.customHeaders["X-One"], "1")
        XCTAssertNil(base.customHeaders["X-One"])
    }
}
