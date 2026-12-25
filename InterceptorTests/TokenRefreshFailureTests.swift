//
//  TokenRefreshFailureTests.swift
//  InterceptorTests
//
//  A token refresh that fails is reported for the token list, and keeps the tokens it had.
//

@testable import Interceptor
@testable import Mudmouth
import os
import SwiftData
import UIKit
import XCTest

@MainActor
final class TokenRefreshFailureTests: XCTestCase {
    private let splatoon2 = "app.splatoon2.nintendo.net"
    private let readFailure = CocoaError(.fileReadCorruptFile)

    private func failScans(of tuberose: Tuberose) {
        let error = readFailure
        tuberose.scanTokens = { _, _, _, _ in throw error }
    }

    /// A tuberose that has refreshed one token from the history.
    private func makeRefreshedTuberose(_ fixture: TuberoseFixture) async throws -> Tuberose {
        try fixture.insertSplatoon2Record(session: "one", capturedAt: .now.addingTimeInterval(-60))
        let tuberose = fixture.makeTuberose()
        await tuberose.refreshTokens()
        XCTAssertEqual(tuberose.tokens.map(\.accessToken), ["one"])
        XCTAssertNil(tuberose.tokenRefreshError)
        return tuberose
    }

    func testALockTimeoutIsReportedAndKeepsTheTokensUntilARetrySucceeds() async throws {
        let fixture = try TuberoseFixture(testCase: self)
        let tuberose = try await makeRefreshedTuberose(fixture)
        let scan = tuberose.scanTokens
        // The real scan, with a short wait for a lock that another holder keeps.
        tuberose.scanTokens = { container, since, paths, lockURL in
            try TokenRecordScanner.scan(
                Tuberose.tokenHosts, in: container, after: since, paths: paths, lockURL: lockURL, lockTimeout: 0.2,
            )
        }
        let heldURL = URL.temporaryDirectory.appending(path: "held-\(UUID().uuidString).lock")
        try holdLock(at: heldURL)
        tuberose.historyLockURL = heldURL
        try fixture.insertSplatoon2Record(session: "two")

        await tuberose.refreshTokens()

        XCTAssertEqual(tuberose.tokenRefreshError, SharedStoreLockError.lockTimeout.localizedDescription)
        XCTAssertEqual(tuberose.tokens.map(\.accessToken), ["one"])

        tuberose.scanTokens = scan
        tuberose.historyLockURL = fixture.lockURL
        await tuberose.refreshTokens()

        XCTAssertNil(tuberose.tokenRefreshError)
        XCTAssertEqual(tuberose.tokens.map(\.accessToken), ["two"])
    }

    func testACancelledRefreshGivesUpItsWaitForTheLockAndReportsNothing() async throws {
        let fixture = try TuberoseFixture(testCase: self)
        let tuberose = try await makeRefreshedTuberose(fixture)
        let heldURL = URL.temporaryDirectory.appending(path: "held-\(UUID().uuidString).lock")
        try holdLock(at: heldURL)
        tuberose.historyLockURL = heldURL
        let refresh = Task { try await tuberose.refreshTokensFromRecords() }
        try await Task.sleep(for: .milliseconds(200))

        let cancelled = ContinuousClock.now
        refresh.cancel()
        let result = await refresh.result

        XCTAssertLessThan(ContinuousClock.now - cancelled, .milliseconds(300))
        XCTAssertThrowsError(try result.get()) { XCTAssertTrue($0 is CancellationError, "\($0)") }
        XCTAssertNil(tuberose.tokenRefreshError)
        XCTAssertEqual(tuberose.tokens.map(\.accessToken), ["one"])
    }

    func testAReadFailureIsReportedAndKeepsTheTokensUntilARetrySucceeds() async throws {
        let fixture = try TuberoseFixture(testCase: self)
        let tuberose = try await makeRefreshedTuberose(fixture)
        let scan = tuberose.scanTokens
        failScans(of: tuberose)

        await assertThrowsErrorAsync { try await tuberose.refreshTokensFromRecords() } verify: {
            XCTAssertEqual(($0 as? CocoaError)?.code, .fileReadCorruptFile)
        }

        XCTAssertEqual(tuberose.tokenRefreshError, readFailure.localizedDescription)
        XCTAssertEqual(tuberose.tokens.map(\.accessToken), ["one"])

        tuberose.scanTokens = scan
        await tuberose.refreshTokens()

        XCTAssertNil(tuberose.tokenRefreshError)
        XCTAssertEqual(tuberose.tokens.map(\.accessToken), ["one"])
    }

    func testARefreshAfterReturningToTheAppReportsItsFailure() async throws {
        let fixture = try TuberoseFixture(testCase: self)
        let tuberose = fixture.makeTuberose(observeLifecycle: true)
        failScans(of: tuberose)

        NotificationCenter.default.post(name: UIApplication.didBecomeActiveNotification, object: nil)

        let reported = await waitUntil { tuberose.tokenRefreshError != nil }
        XCTAssertTrue(reported)
        XCTAssertEqual(tuberose.tokenRefreshError, readFailure.localizedDescription)
    }

    func testARefreshAfterAConsentGrantReportsItsFailure() async throws {
        let fixture = try TuberoseFixture(testCase: self, consented: false)
        fixture.storage.local[splatoon2] = try TokenFixture.token(host: splatoon2)
        let tuberose = fixture.makeTuberose(observeLifecycle: true)
        failScans(of: tuberose)

        CaptureAuthorization.grant(in: fixture.consentStore)

        let reported = await waitUntil { tuberose.tokenRefreshError != nil }
        XCTAssertTrue(reported)
        XCTAssertEqual(tuberose.tokenRefreshError, readFailure.localizedDescription)
        XCTAssertEqual(tuberose.tokens.map(\.host), [splatoon2])
    }

    func testARefreshForATappedNotificationReportsItsFailure() async throws {
        let fixture = try TuberoseFixture(testCase: self)
        try fixture.insertSplatoon2Record(session: "one")
        let id = try XCTUnwrap(fixture.context.fetch(FetchDescriptor<Record>()).first?.id)
        let tuberose = fixture.makeTuberose()
        failScans(of: tuberose)

        await assertThrowsErrorAsync { try await tuberose.setToken(recordID: id.uuidString) }

        XCTAssertEqual(tuberose.tokenRefreshError, readFailure.localizedDescription)
    }

    func testAnOvertakenRefreshDoesNotReportItsFailure() async throws {
        let fixture = try TuberoseFixture(testCase: self)
        let tuberose = fixture.makeTuberose()
        let gate = MainActorGate()
        let scans = OSAllocatedUnfairLock(initialState: 0)
        let error = readFailure
        tuberose.scanTokens = { _, _, _, _ in
            let number = scans.withLock { count in
                count += 1
                return count
            }
            guard number == 1 else { return [] }
            await gate.wait()
            throw error
        }
        let first = Task { await tuberose.refreshTokens() }
        await gate.entered()

        await tuberose.refreshTokens()
        gate.open()
        await first.value

        XCTAssertNil(tuberose.tokenRefreshError)
    }

    func testAClosedHistoryIsNotReportedAsAFailedRefresh() async throws {
        let fixture = try TuberoseFixture(testCase: self)
        let tuberose = fixture.makeTuberose()
        fixture.history.simulateStoreFailure()

        await tuberose.refreshTokens()

        XCTAssertNil(tuberose.tokenRefreshError)
    }

    func testWithdrawingConsentClearsTheFailureAndReportsNoNewOne() async throws {
        let fixture = try TuberoseFixture(testCase: self)
        let tuberose = fixture.makeTuberose()
        failScans(of: tuberose)
        await tuberose.refreshTokens()
        XCTAssertNotNil(tuberose.tokenRefreshError)

        tuberose.revokeCaptureConsent()
        XCTAssertNil(tuberose.tokenRefreshError)
        await tuberose.refreshTokens()

        XCTAssertNil(tuberose.tokenRefreshError)
    }
}
