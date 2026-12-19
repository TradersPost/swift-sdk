import XCTest
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import TradersPost

private let token = "contract-test-token"

private struct Recorded: Decodable {
    let method: String
    let path: String
    let headers: [String: String]
    let query: [String: String]
}

final class ContractTests: XCTestCase {
    private func baseURL() throws -> String {
        guard let url = ProcessInfo.processInfo.environment["CONTRACT_BASE_URL"], !url.isEmpty else {
            throw XCTSkip("CONTRACT_BASE_URL is not set: start `node contract/server.js 8089` and set it to http://127.0.0.1:8089")
        }
        return url
    }

    private func configuration(_ base: String, token: String) -> TradersPostAPIConfiguration {
        TradersPostAPIConfiguration(token: token, basePath: base)
    }

    private func mock(_ base: String, _ path: String) async throws -> Data {
        let (data, _) = try await URLSession.shared.data(from: URL(string: base + path)!)
        return data
    }

    func testAccountGetWithTheRightTokenParsesTheAccount() async throws {
        let base = try baseURL()

        let account = try await AccountAPI.accountGet(apiConfiguration: configuration(base, token: token))

        XCTAssertEqual(account.id, "9a4c2e17-3d58-4b60-a1f9-7c0e5d8b3a26")
        XCTAssertEqual(account.name, "Wage Capital")
        XCTAssertTrue(account.isActive)
        XCTAssertEqual(account.timezone, "America/New_York")
    }

    func testAccountGetWithAWrongTokenRaisesTheTypedUnauthorizedError() async throws {
        let base = try baseURL()

        do {
            _ = try await AccountAPI.accountGet(apiConfiguration: configuration(base, token: "wrong-token"))
            XCTFail("expected an ErrorResponse")
        } catch {
            guard case let .error(status, data, _, _) = error else { return XCTFail("unexpected error \(error)") }
            XCTAssertEqual(status, 401)
            let problem = try JSONDecoder().decode(Problem.self, from: try XCTUnwrap(data))
            XCTAssertEqual(problem.code, "invalid_token")
            XCTAssertEqual(problem.status, 401)
        }
    }

    func testStrategiesEnableSendsTheIdempotencyKeyAndParsesTheOutcome() async throws {
        let base = try baseURL()
        _ = try await mock(base, "/__reset")
        // The generated method takes a UUID for the strategy id, so the mock is called with one instead of `strat-1`.
        let id = UUID(uuidString: "5d0a3c7e-1b2f-4e8a-9c64-0f7a2b1d3e55")!

        let outcome = try await StrategiesAPI.strategiesEnable(id: id, idempotencyKey: "key-123", apiConfiguration: configuration(base, token: token))

        guard case let .typeStrategiesEnableWritten(written) = outcome else { return XCTFail("unexpected outcome \(outcome)") }
        XCTAssertFalse(written.dryRun)
        XCTAssertTrue(written.result.enabled)
        XCTAssertTrue(written.result.changed)

        let seen = try JSONDecoder().decode([Recorded].self, from: try await mock(base, "/__requests"))
        XCTAssertEqual(seen.count, 1)
        XCTAssertEqual(seen.first?.method, "POST")
        XCTAssertEqual(seen.first?.path, "/v1/strategies/" + id.uuidString + "/enable")
        XCTAssertEqual(seen.first?.headers["idempotency-key"], "key-123")
        XCTAssertEqual(seen.first?.headers["authorization"], "Bearer " + token)
        XCTAssertTrue(seen.first?.headers["user-agent"]?.hasPrefix("traderspost-swift/") == true)
    }

    func testStrategiesEnableDryRunAnswersThePreviewedOutcome() async throws {
        let base = try baseURL()
        _ = try await mock(base, "/__reset")
        let id = UUID(uuidString: "5d0a3c7e-1b2f-4e8a-9c64-0f7a2b1d3e55")!

        let outcome = try await StrategiesAPI.strategiesEnable(id: id, dryRun: true, apiConfiguration: configuration(base, token: token))

        guard case let .typeStrategiesEnablePreviewed(previewed) = outcome else { return XCTFail("unexpected outcome \(outcome)") }
        XCTAssertTrue(previewed.dryRun)
        XCTAssertNil(previewed.result)
        XCTAssertEqual(previewed.preview.wouldChange.count, 1)
        XCTAssertEqual(previewed.preview.wouldChange.first?.id, "b80bb774-0288-4fda-81f2-01890375a60c")
        XCTAssertEqual(previewed.preview.wouldChange.first?.name, "Momentum")

        let seen = try JSONDecoder().decode([Recorded].self, from: try await mock(base, "/__requests"))
        XCTAssertEqual(seen.count, 1)
        XCTAssertEqual(seen.first?.method, "POST")
        XCTAssertEqual(seen.first?.path, "/v1/strategies/" + id.uuidString + "/enable")
        XCTAssertEqual(seen.first?.query["dry_run"], "true")
    }
}
