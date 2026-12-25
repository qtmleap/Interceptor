//
//  CaptureFailureVisibilityTests.swift
//  InterceptorTests
//
//  Failed exchanges stay visible per host, explained, and erasable.
//

@testable import Interceptor
@testable import Mudmouth
import MudmouthHTTPHooks
import SwiftData
import XCTest

@MainActor
final class CaptureFailureVisibilityTests: XCTestCase {
    private struct ClearFailure: LocalizedError {
        var errorDescription: String? { "The failure log is locked" }
    }

    private func failure(_ host: String) -> CaptureFailure {
        CaptureFailure(host: host, reason: HTTPExchangeFailureReason.aborted.rawValue)
    }

    func testAHostWithOnlyFailuresGetsARow() throws {
        let fixture = try TuberoseFixture(testCase: self)

        let summaries = try HostSummary.load(
            in: fixture.container, failures: [failure("b.example.com"), failure("a.example.com"), failure("B.example.com")],
        )

        XCTAssertEqual(summaries, [
            HostSummary(host: "a.example.com", count: 0, failureCount: 1),
            HostSummary(host: "b.example.com", count: 0, failureCount: 2),
        ])
    }

    func testRecordedAndFailedExchangesAreCountedPerHost() throws {
        let fixture = try TuberoseFixture(testCase: self)
        let host = try fixture.insertGroup { _ in }.host

        let summaries = try HostSummary.load(
            in: fixture.container, failures: [failure(host.uppercased()), failure("zz.example.com"), failure(host)],
        )

        XCTAssertEqual(summaries, [
            HostSummary(host: host, count: 4, failureCount: 2),
            HostSummary(host: "zz.example.com", count: 0, failureCount: 1),
        ])
    }

    private func localized(_ key: String, _ language: String) throws -> String {
        let path = try XCTUnwrap(Bundle.main.path(forResource: language, ofType: "lproj"))
        return try XCTUnwrap(Bundle(path: path)).localizedString(forKey: key, value: "missing", table: nil)
    }

    func testEveryFailureReasonIsExplainedInBothLanguages() throws {
        let other = RecentFailuresSection.messageKey(for: "something_new")
        var keys = [other]
        for reason in HTTPExchangeFailureReason.allCases {
            let key = RecentFailuresSection.messageKey(for: reason.rawValue)
            XCTAssertNotEqual(key, other, reason.rawValue)
            keys.append(key)
        }
        XCTAssertEqual(Set(keys).count, keys.count, "Each reason has its own explanation")
        for key in keys {
            for language in ["en", "ja"] {
                XCTAssertNotEqual(try localized(key, language), "missing", "\(language) \(key)")
                XCTAssertNotEqual(try localized(key, language), key, "\(language) \(key)")
            }
        }
    }

    func testTLSFailuresAreExplained() throws {
        let rejected = RecentFailuresSection.messageKey(for: "tls_client_rejected")
        let upstream = RecentFailuresSection.messageKey(for: "tls_upstream_failed")

        XCTAssertEqual(try localized(rejected, "en"), "Client rejected capture certificate (app may use certificate pinning)")
        XCTAssertEqual(try localized(rejected, "ja"), "クライアントが証明書を拒否しました（証明書ピンニングの可能性）")
        XCTAssertEqual(try localized(upstream, "en"), "Upstream TLS handshake failed")
        XCTAssertEqual(try localized(upstream, "ja"), "接続先サーバーとのTLSハンドシェイクに失敗しました")
    }

    func testAFailureLogThatCannotBeClearedDoesNotSkipTheOtherDeletions() async throws {
        let fixture = try TuberoseFixture(testCase: self)
        try fixture.insertSplatoon2Record(session: "one")
        let tuberose = fixture.makeTuberose()
        try await tuberose.refreshTokensFromRecords(in: fixture.context)
        XCTAssertFalse(fixture.storage.local.isEmpty)
        fixture.failures.clearError = ClearFailure()

        await assertThrowsErrorAsync { try await tuberose.clearAllCapturedData(in: fixture.context) } verify: { error in
            XCTAssertEqual((error as? DataErasureFailure)?.failures.map(\.part), [.failureLog])
            XCTAssertTrue(error.localizedDescription.contains("The failure log is locked"))
        }

        XCTAssertEqual(fixture.failures.clears, 1)
        XCTAssertTrue(fixture.storage.local.isEmpty)
        XCTAssertTrue(tuberose.tokens.isEmpty)
        XCTAssertEqual(try ModelContext(fixture.container).fetchCount(FetchDescriptor<Record>()), 0)
    }

    func testClearingHistoryReportsTheFailureLogAfterDeletingTheRecords() async throws {
        let fixture = try TuberoseFixture(testCase: self)
        try fixture.insertSplatoon2Record(session: "one")
        let tuberose = fixture.makeTuberose()
        fixture.failures.clearError = ClearFailure()

        await assertThrowsErrorAsync { try await tuberose.clearAllHistory(in: fixture.context) } verify: { error in
            XCTAssertEqual((error as? DataErasureFailure)?.failures.map(\.part), [.failureLog])
        }

        XCTAssertEqual(try ModelContext(fixture.container).fetchCount(FetchDescriptor<Record>()), 0)
    }
}
