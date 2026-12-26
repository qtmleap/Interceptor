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

    /// Holds the first call made through `install`, on the thread that makes it, until the semaphore is signalled.
    private func hold(_ install: (@escaping @Sendable (String) -> Void) -> Void) -> Hold {
        let entered = expectation(description: "The Keychain is being used")
        let release = DispatchSemaphore(value: 0)
        let isFirst = OSAllocatedUnfairLock(initialState: true)
        let held = splatoon2
        install { host in
            guard host == held, isFirst.withLock({ first in defer { first = false }; return first }) else { return }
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
