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
    fileprivate let splatoon2 = "app.splatoon2.nintendo.net"
    private let readFailure = CocoaError(.fileReadCorruptFile)

    private func failScans(of tuberose: Tuberose) {
        let error = readFailure
        tuberose.scanTokens = { _, _, _, _, _ in throw error }
    }

    /// A tuberose that has refreshed one token from the history.
    fileprivate func makeRefreshedTuberose(_ fixture: TuberoseFixture, observeLifecycle: Bool = false) async throws -> Tuberose {
        try fixture.insertSplatoon2Record(session: "one", capturedAt: .now.addingTimeInterval(-60))
        let tuberose = fixture.makeTuberose(observeLifecycle: observeLifecycle)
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
        tuberose.scanTokens = { container, since, paths, _, lockURL in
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
        await tuberose.storedTokenLoad?.value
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
        tuberose.scanTokens = { _, _, _, _, _ in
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
        await fixture.history.waitForOpen()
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

/// Refreshes the app owns and ends, and storage that cannot be read.
extension TokenRefreshFailureTests {
    /// Takes the history lock on its own descriptor. Closing it, which the caller must do, releases the lock.
    private func takeLock(at url: URL) -> Int32 {
        let descriptor = open(url.path, O_CREAT | O_RDWR, 0o600)
        XCTAssertGreaterThanOrEqual(descriptor, 0)
        XCTAssertEqual(flock(descriptor, LOCK_EX | LOCK_NB), 0)
        return descriptor
    }

    /// Starts a refresh that waits for a held lock, ends it with `end`, and expects it to give up at once, silently.
    private func assertEndsAWaitingRefresh(
        observeLifecycle: Bool = false,
        start: (Tuberose, _ recordID: String) -> Void,
        end: (Tuberose) -> Void,
        file: StaticString = #filePath,
        line: UInt = #line,
    ) async throws {
        let fixture = try TuberoseFixture(testCase: self)
        let tuberose = try await makeRefreshedTuberose(fixture, observeLifecycle: observeLifecycle)
        try fixture.insertSplatoon2Record(session: "two")
        var newest = FetchDescriptor<Record>(sortBy: [SortDescriptor(\Record.capturedAt, order: .reverse)])
        newest.fetchLimit = 1
        let recordID = try XCTUnwrap(fixture.context.fetch(newest).first?.id.uuidString)
        let writes = fixture.storage.writeCount
        let descriptor = takeLock(at: fixture.lockURL)
        var isHeld = true
        defer { if isHeld { close(descriptor) } }

        start(tuberose, recordID)
        let task = try XCTUnwrap(tuberose.tokenRefreshTask, file: file, line: line)
        try await Task.sleep(for: .milliseconds(200))
        let ended = ContinuousClock.now
        end(tuberose)
        await task.value

        XCTAssertLessThan(ContinuousClock.now - ended, .milliseconds(300), file: file, line: line)
        // Had anything gone on waiting for the lock, it would read the new record now.
        close(descriptor)
        isHeld = false
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(tuberose.tokens.map(\.accessToken).filter { $0 == "two" }, [], file: file, line: line)
        XCTAssertEqual(fixture.storage.writeCount, writes, file: file, line: line)
        XCTAssertNil(tuberose.tokenRefreshError, file: file, line: line)
    }

    func testLeavingTheForegroundEndsTheRefreshStartedByReturningToIt() async throws {
        for name in [UIApplication.didEnterBackgroundNotification, UIApplication.willResignActiveNotification] {
            try await assertEndsAWaitingRefresh(observeLifecycle: true) { _, _ in
                NotificationCenter.default.post(name: UIApplication.didBecomeActiveNotification, object: nil)
            } end: { tuberose in
                NotificationCenter.default.post(name: name, object: nil)
                XCTAssertNil(tuberose.tokenRefreshTask, name.rawValue)
            }
        }
    }

    func testWithdrawingConsentEndsAScheduledRefresh() async throws {
        try await assertEndsAWaitingRefresh { tuberose, _ in
            tuberose.scheduleTokenRefresh()
        } end: {
            $0.revokeCaptureConsent()
        }
    }

    /// The record of the notification is looked up under the lock too.
    func testATappedNotificationsRefreshIsEndedWhileItLooksUpTheRecord() async throws {
        try await assertEndsAWaitingRefresh { tuberose, recordID in
            tuberose.scheduleTokenRefresh(forTappedRecord: recordID)
        } end: {
            $0.cancelTokenRefresh()
        }
    }

    func testEndingATappedNotificationsRefreshAlsoEndsTheOneItFollows() async throws {
        try await assertEndsAWaitingRefresh { tuberose, recordID in
            tuberose.scheduleTokenRefresh()
            tuberose.scheduleTokenRefresh(forTappedRecord: recordID)
        } end: {
            $0.cancelTokenRefresh()
        }
    }

    func testATappedNotificationWithoutARecordDoesNotDropTheRunningRefresh() async throws {
        let fixture = try TuberoseFixture(testCase: self)
        try fixture.insertSplatoon2Record(session: "one")
        let tuberose = fixture.makeTuberose()

        tuberose.scheduleTokenRefresh()
        await tuberose.scheduleTokenRefresh(forTappedRecord: UUID().uuidString).value

        XCTAssertEqual(tuberose.tokens.map(\.accessToken), ["one"])
        XCTAssertNil(tuberose.tokenRefreshError)
    }

    func testAnUnreadableKeychainEntryKeepsTheShownTokenUntilARetryReadsIt() async throws {
        let fixture = try TuberoseFixture(testCase: self)
        let tuberose = try await makeRefreshedTuberose(fixture)
        fixture.storage.readErrorHosts = [splatoon2]

        await tuberose.refreshTokens()

        XCTAssertEqual(tuberose.tokens.map(\.accessToken), ["one"])
        XCTAssertEqual(tuberose.tokenRefreshError, TokenStorageUnreadable().localizedDescription)

        fixture.storage.readErrorHosts = []
        await tuberose.refreshTokens()

        XCTAssertEqual(tuberose.tokens.map(\.accessToken), ["one"])
        XCTAssertNil(tuberose.tokenRefreshError)
    }

    func testTheUnreadableStorageErrorIsDescribedInBothLanguages() throws {
        for language in ["en", "ja"] {
            let path = try XCTUnwrap(Bundle.main.path(forResource: language, ofType: "lproj"))
            let value = try XCTUnwrap(Bundle(path: path))
                .localizedString(forKey: "TOKEN_STORAGE_UNREADABLE", value: "missing", table: nil)
            XCTAssertNotEqual(value, "missing", language)
        }
    }
}
