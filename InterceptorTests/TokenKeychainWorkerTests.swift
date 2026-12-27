//
//  TokenKeychainWorkerTests.swift
//  InterceptorTests
//
//  The Keychain is only used off the main actor, one operation at a time, and no write outlives a deletion.
//

@testable import Interceptor
@testable import Mudmouth
import os
import UIKit
import XCTest

@MainActor
final class TokenKeychainWorkerTests: XCTestCase {
    private let splatoon2 = "app.splatoon2.nintendo.net"
    private let splatoon3 = "api.lp1.av5ja.srv.nintendo.net"
    private let smash = "app.smashbros.nintendo.net"

    private typealias Hold = (entered: XCTestExpectation, release: DispatchSemaphore)

    /// Holds the first call made through `install`, or a later `occurrence`, on the thread that makes it, until the
    /// semaphore is signalled.
    private func hold(occurrence: Int = 1, _ install: (@escaping @Sendable (String) -> Void) -> Void) -> Hold {
        let entered = expectation(description: "The Keychain is being used")
        let release = DispatchSemaphore(value: 0)
        let calls = OSAllocatedUnfairLock(initialState: 0)
        let held = splatoon2
        install { host in
            guard host == held, calls.withLock({ count in count += 1; return count }) == occurrence else { return }
            entered.fulfill()
            // Bounded, so that a call on the main thread fails the test rather than hang it.
            _ = release.wait(timeout: .now() + 5)
        }
        return (entered, release)
    }

    private func scanResult(_ accessToken: String) throws -> TokenRecordScanner.Result {
        let token = try TokenFixture.token(host: splatoon2, accessToken: accessToken)
        return TokenRecordScanner.Result(host: splatoon2, newest: .now, match: .init(token: token, capturedAt: .now))
    }

    // MARK: - Off the main actor

    func testReturningToTheAppRefreshesOffTheMainThread() async throws {
        let fixture = try TuberoseFixture(testCase: self)
        let notifications = NotificationCenter()
        let tuberose = fixture.makeTuberose(observeLifecycle: true, notifications: notifications)
        await tuberose.storedTokenLoad?.value
        try fixture.insertSplatoon2Record(session: "one")

        notifications.post(name: UIApplication.didBecomeActiveNotification, object: nil)
        await tuberose.tokenRefreshTask?.value

        XCTAssertEqual(tuberose.tokens.map(\.accessToken), ["one"])
        XCTAssertEqual(fixture.storage.writeCount, 1)
        XCTAssertEqual(fixture.storage.mainThreadAccessCount, 0)
    }

    func testGrantingConsentLoadsAndMigratesOffTheMainThread() async throws {
        let fixture = try TuberoseFixture(testCase: self, consented: false)
        let local = try TokenFixture.token(host: splatoon2)
        let synced = try TokenFixture.token(host: splatoon3)
        fixture.storage.local[splatoon2] = local
        fixture.storage.legacy[splatoon3] = synced
        let tuberose = fixture.makeTuberose(observeLifecycle: true)
        XCTAssertNil(tuberose.storedTokenLoad)
        XCTAssertEqual(fixture.storage.readCount, 0)

        CaptureAuthorization.grant(in: fixture.consentStore)
        let isLoading = await waitUntil { tuberose.storedTokenLoad != nil }
        XCTAssertTrue(isLoading)
        await tuberose.storedTokenLoad?.value
        await tuberose.tokenRefreshTask?.value

        XCTAssertEqual(tuberose.tokens, [synced, local])
        XCTAssertEqual(fixture.storage.local[splatoon3], synced)
        XCTAssertGreaterThan(fixture.storage.legacyReadCount, 0)
        XCTAssertEqual(fixture.storage.mainThreadAccessCount, 0)
    }

    func testMigrationAtLaunchAndDeletionRunOffTheMainThread() async throws {
        let fixture = try TuberoseFixture(testCase: self)
        let synced = try TokenFixture.token(host: splatoon3)
        fixture.storage.legacy[splatoon3] = synced
        let tuberose = await fixture.makeLoadedTuberose()
        XCTAssertEqual(tuberose.tokens, [synced])
        XCTAssertEqual(fixture.storage.local, [splatoon3: synced])

        try await tuberose.deleteToken(forHost: splatoon3)
        try await tuberose.clearAllStoredTokens()

        XCTAssertTrue(fixture.storage.local.isEmpty)
        XCTAssertGreaterThan(fixture.storage.deleteCount, 0)
        XCTAssertEqual(fixture.storage.mainThreadAccessCount, 0)
    }

    // MARK: - Writes and deletions

    func testADeletionBeatsARefreshWriteHeldInTheKeychain() async throws {
        let fixture = try TuberoseFixture(testCase: self)
        try fixture.insertSplatoon2Record(session: "one")
        let tuberose = await fixture.makeLoadedTuberose()
        let write = hold { fixture.storage.onWrite = $0 }
        let refresh = Task { try await tuberose.refreshTokensFromRecords() }
        await fulfillment(of: [write.entered], timeout: 5)

        let deletion = Task { try await tuberose.deleteToken(forHost: splatoon2) }
        let requested = await waitUntil { tuberose.tokenDeletionGeneration > 0 }
        XCTAssertTrue(requested)
        write.release.signal()
        try await deletion.value
        try await refresh.value

        XCTAssertNil(fixture.storage.local[splatoon2])
        XCTAssertTrue(tuberose.tokens.isEmpty)
        XCTAssertNil(tuberose.lastProcessedRecordDate[splatoon2])
        try await tuberose.refreshTokensFromRecords()
        XCTAssertNil(fixture.storage.local[splatoon2])
        XCTAssertEqual(fixture.storage.writeCount, 1)
    }

    /// The write is queued first, behind the read of the launch, and the deletion is asked for before it runs.
    func testAWriteStillQueuedWhenADeletionIsAskedForIsNotMade() async throws {
        let fixture = try TuberoseFixture(testCase: self)
        let generation = try await fixture.history.withHistoryContainer { _, generation in generation }
        let results = try [scanResult("scanned")]
        let read = hold { fixture.storage.onRead = $0 }
        let tuberose = fixture.makeTuberose()
        await fulfillment(of: [read.entered], timeout: 5)

        let apply = Task { try await tuberose.applyScanResults(results, from: generation) }
        let queued = await waitUntil { tuberose.lastProcessedRecordDate[splatoon2] != nil }
        XCTAssertTrue(queued)
        let deletion = Task { try await tuberose.deleteToken(forHost: splatoon2) }
        let requested = await waitUntil { tuberose.tokenDeletionGeneration > 0 }
        XCTAssertTrue(requested)
        read.release.signal()
        try await apply.value
        try await deletion.value
        await tuberose.storedTokenLoad?.value

        XCTAssertEqual(fixture.storage.writeCount, 0)
        XCTAssertNil(fixture.storage.local[splatoon2])
        XCTAssertTrue(tuberose.tokens.isEmpty)
    }

    /// A scan made while the deletion is queued may hold an older token, which no digest rules out.
    func testAWriteQueuedBehindADeletionIsNotMade() async throws {
        let fixture = try TuberoseFixture(testCase: self)
        fixture.storage.local[splatoon2] = try TokenFixture.token(host: splatoon2, accessToken: "deleted")
        let generation = try await fixture.history.withHistoryContainer { _, generation in generation }
        let results = try [scanResult("older")]
        let read = hold { fixture.storage.onRead = $0 }
        let tuberose = fixture.makeTuberose()
        await fulfillment(of: [read.entered], timeout: 5)

        let deletion = Task { try await tuberose.deleteToken(forHost: splatoon2) }
        let requested = await waitUntil { tuberose.tokenDeletionGeneration > 0 }
        XCTAssertTrue(requested)
        let apply = Task { try await tuberose.applyScanResults(results, from: generation) }
        let queued = await waitUntil { tuberose.lastProcessedRecordDate[splatoon2] != nil }
        XCTAssertTrue(queued)
        read.release.signal()
        try await deletion.value
        try await apply.value
        await tuberose.storedTokenLoad?.value

        XCTAssertEqual(fixture.storage.writeCount, 0)
        XCTAssertNil(fixture.storage.local[splatoon2])
        XCTAssertTrue(tuberose.tokens.isEmpty)
    }

    // MARK: - Withdrawal of consent

    /// The second read of the host is the one the copy makes before writing; the first belongs to the load.
    func testAWithdrawalDuringTheReadOfAMigrationStopsItsWrite() async throws {
        let fixture = try TuberoseFixture(testCase: self)
        fixture.storage.legacy[splatoon2] = try TokenFixture.token(host: splatoon2, accessToken: "synced")
        let read = hold(occurrence: 2) { fixture.storage.onRead = $0 }
        let tuberose = fixture.makeTuberose()
        await fulfillment(of: [read.entered], timeout: 5)

        let isDrained = OSAllocatedUnfairLock(initialState: false)
        let withdrawal = Task {
            let result = await tuberose.withdrawCaptureConsentAndWait {}
            isDrained.withLock { $0 = true }
            return result
        }
        let isDraining = await waitUntil { tuberose.tokenKeychain.drainCount > 0 }
        XCTAssertTrue(isDraining)
        XCTAssertFalse(tuberose.isConsentGranted)
        XCTAssertFalse(isDrained.withLock { $0 }, "The withdrawal waits for the Keychain operation under way")
        read.release.signal()
        _ = await withdrawal.value
        await tuberose.storedTokenLoad?.value

        XCTAssertEqual(fixture.storage.writeCount, 0)
        XCTAssertTrue(fixture.storage.local.isEmpty)
    }

    func testAWithdrawalDuringTheComparisonReadOfARefreshStopsItsWrite() async throws {
        let fixture = try TuberoseFixture(testCase: self)
        try fixture.insertSplatoon2Record(session: "one")
        let tuberose = await fixture.makeLoadedTuberose()
        let read = hold { fixture.storage.onRead = $0 }
        let refresh = Task { try await tuberose.refreshTokensFromRecords() }
        await fulfillment(of: [read.entered], timeout: 5)

        let withdrawal = Task { await tuberose.withdrawCaptureConsentAndWait {} }
        let revoked = await waitUntil { !tuberose.isConsentGranted }
        XCTAssertTrue(revoked)
        read.release.signal()
        _ = await withdrawal.value
        _ = await refresh.result

        XCTAssertEqual(fixture.storage.writeCount, 0)
        XCTAssertTrue(fixture.storage.local.isEmpty)
        XCTAssertNil(tuberose.lastProcessedRecordDate[splatoon2])

        try await tuberose.clearAllStoredTokens()
        XCTAssertGreaterThan(fixture.storage.deleteCount, 0, "Deleting needs no consent")
    }

    /// The new consent does not revive a write found under the one withdrawn.
    func testAWriteFoundBeforeAWithdrawalIsNotMadeAfterConsentIsGrantedAgain() async throws {
        let fixture = try TuberoseFixture(testCase: self)
        try fixture.insertSplatoon2Record(session: "one")
        let tuberose = await fixture.makeLoadedTuberose()
        let read = hold { fixture.storage.onRead = $0 }
        let refresh = Task { try await tuberose.refreshTokensFromRecords() }
        await fulfillment(of: [read.entered], timeout: 5)

        tuberose.revokeCaptureConsent()
        CaptureAuthorization.grant(in: fixture.consentStore)
        read.release.signal()
        _ = await refresh.result

        XCTAssertEqual(fixture.storage.writeCount, 0)
        XCTAssertNil(tuberose.lastProcessedRecordDate[splatoon2], "It is looked at again")
        try await tuberose.refreshTokensFromRecords()
        XCTAssertEqual(fixture.storage.local[splatoon2]?.accessToken, "one")
    }

    // MARK: - Withdrawal inside the Keychain storage

    /// The reads of the host are the one of the load, the comparison of the refresh, and the one `KeychainTokenStorage`
    /// makes before it writes, which is the one held.
    func testAWithdrawalDuringTheExistenceReadOfARefreshChangesNothing() async throws {
        let fixture = try TuberoseFixture(testCase: self)
        let items = FakeTokenKeychainItems()
        try items.seed(TokenFixture.token(host: splatoon2), forHost: splatoon2)
        let tuberose = fixture.makeTuberose(tokenStorage: KeychainTokenStorage(items: items))
        await tuberose.storedTokenLoad?.value
        try fixture.insertSplatoon2Record(session: "one")
        let read = hold(occurrence: 2) { items.onRead = $0 }
        let refresh = Task { try await tuberose.refreshTokensFromRecords() }
        await fulfillment(of: [read.entered], timeout: 5)

        tuberose.revokeCaptureConsent()
        read.release.signal()
        _ = await refresh.result

        XCTAssertEqual(items.changes, [])
        XCTAssertNil(tuberose.lastProcessedRecordDate[splatoon2], "It is looked at again")

        CaptureAuthorization.grant(in: fixture.consentStore)
        try await tuberose.refreshTokensFromRecords()
        XCTAssertEqual(items.changes, [.update], "The held read was on the way to a write")
    }

    /// The reads of the host are the one of the load, the one of the copy, and the one `KeychainTokenStorage` makes
    /// before it writes, which is the one held.
    func testAWithdrawalDuringTheExistenceReadOfAMigrationChangesNothing() async throws {
        let fixture = try TuberoseFixture(testCase: self)
        let items = FakeTokenKeychainItems()
        try items.seed(TokenFixture.token(host: splatoon2), forHost: splatoon2, synchronized: true)
        let read = hold(occurrence: 3) { items.onRead = $0 }
        let tuberose = fixture.makeTuberose(tokenStorage: KeychainTokenStorage(items: items))
        await fulfillment(of: [read.entered], timeout: 5)

        tuberose.revokeCaptureConsent()
        read.release.signal()
        await tuberose.storedTokenLoad?.value
        await tuberose.tokenKeychain.drain()

        XCTAssertEqual(items.changes, [])

        CaptureAuthorization.grant(in: fixture.consentStore)
        try await tuberose.loadStoredTokens()
        XCTAssertEqual(items.changes, [.add], "The held read was on the way to a write")
    }

    /// Against the real Keychain, which `add` and `update` call directly.
    func testTheKeychainStorageAddsUpdatesAndRemovesThisDevicesItem() throws {
        let storage = KeychainTokenStorage(service: "InterceptorTests.\(UUID().uuidString)")
        addTeardownBlock { [splatoon2] in try storage.deleteToken(forHost: splatoon2) }
        let first = try TokenFixture.token(host: splatoon2, accessToken: "first")
        let second = try TokenFixture.token(host: splatoon2, accessToken: "second")

        XCTAssertFalse(try storage.setToken(first, forHost: splatoon2) { false })
        XCTAssertNil(try storage.token(forHost: splatoon2))
        try storage.setToken(first, forHost: splatoon2)
        XCTAssertEqual(try storage.token(forHost: splatoon2), first)
        XCTAssertNil(try storage.legacyToken(forHost: splatoon2), "It is not synced")
        try storage.setToken(second, forHost: splatoon2)
        XCTAssertEqual(try storage.token(forHost: splatoon2), second)
        try storage.deleteToken(forHost: splatoon2)
        XCTAssertNil(try storage.token(forHost: splatoon2))
    }

    // MARK: - Failures

    func testAFailedComparisonReadKeepsTheStoredTokenAndIsRetried() async throws {
        let fixture = try TuberoseFixture(testCase: self)
        let stored = try TokenFixture.token(host: splatoon2)
        fixture.storage.local[splatoon2] = stored
        let tuberose = await fixture.makeLoadedTuberose()
        try fixture.insertSplatoon2Record(session: "one")
        // Writes are left to succeed.
        fixture.storage.readErrorHosts = [splatoon2]

        await assertThrowsErrorAsync { try await tuberose.refreshTokensFromRecords() } verify: {
            XCTAssertEqual($0 as? MockTokenStorage.Failure, .read)
        }

        XCTAssertEqual(fixture.storage.writeCount, 0)
        XCTAssertEqual(fixture.storage.local[splatoon2], stored)
        XCTAssertEqual(tuberose.tokens, [stored])
        XCTAssertNotNil(tuberose.tokenRefreshError)
        XCTAssertNil(tuberose.lastProcessedRecordDate[splatoon2], "It is looked at again")

        fixture.storage.readErrorHosts = []
        try await tuberose.refreshTokensFromRecords()
        XCTAssertEqual(fixture.storage.local[splatoon2]?.accessToken, "one")
        XCTAssertEqual(tuberose.tokens.map(\.accessToken), ["one"])
        XCTAssertNil(tuberose.tokenRefreshError)
    }

    func testAFailedWriteDuringTheLaunchReadStillShowsTheStoredTokens() async throws {
        let fixture = try TuberoseFixture(testCase: self)
        let stored = try TokenFixture.token(host: smash)
        fixture.storage.local[smash] = stored
        fixture.storage.writeErrorHosts = [splatoon2]
        try fixture.insertSplatoon2Record(session: "one")
        let read = hold { fixture.storage.onRead = $0 }
        let tuberose = fixture.makeTuberose()
        await fulfillment(of: [read.entered], timeout: 5)

        let refresh = Task { try await tuberose.refreshTokensFromRecords() }
        let queued = await waitUntil { tuberose.lastProcessedRecordDate[splatoon2] != nil }
        XCTAssertTrue(queued)
        read.release.signal()
        await assertThrowsErrorAsync { try await refresh.value } verify: {
            XCTAssertEqual($0 as? MockTokenStorage.Failure, .write)
        }
        await tuberose.storedTokenLoad?.value

        XCTAssertEqual(tuberose.tokens, [stored])
        XCTAssertNotNil(tuberose.tokenRefreshError)
        XCTAssertNil(tuberose.lastProcessedRecordDate[splatoon2], "It is looked at again")
        fixture.storage.writeErrorHosts = []
        try await tuberose.refreshTokensFromRecords()
        XCTAssertEqual(tuberose.tokens.map(\.accessToken), ["one", "stored"])
        XCTAssertNil(tuberose.tokenRefreshError)
    }
}
