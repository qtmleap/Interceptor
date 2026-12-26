//
//  TokenDeletionIntentTests.swift
//  InterceptorTests
//
//  A process stopped between the removal of a token and the note of it does not bring an older copy back.
//

import Foundation
@testable import Interceptor
@testable import Mudmouth
import os
import XCTest

@MainActor
final class TokenDeletionIntentTests: XCTestCase {
    private let splatoon2 = "app.splatoon2.nintendo.net"

    private func ledger(_ fixture: TuberoseFixture) -> TokenDeletionLedger {
        TokenDeletionLedger(defaults: fixture.consentStore)
    }

    /// The local token is gone, the intent is listed and no date was written. An old version's synced copy is left.
    private func interrupted() throws -> (fixture: TuberoseFixture, synced: AccessToken) {
        let fixture = try TuberoseFixture(testCase: self)
        let synced = try TokenFixture.token(host: splatoon2, accessToken: "synced")
        fixture.storage.legacy[splatoon2] = synced
        ledger(fixture).pendingDeletions = [splatoon2]
        return (fixture, synced)
    }

    func testNeitherDisplayNorMigrationRestoresATokenAfterARemovalThatWasNeverNoted() async throws {
        let (fixture, synced) = try interrupted()
        let worker = TokenKeychainWorker(storage: fixture.storage)
        await worker.migrate([splatoon2: synced], after: worker.deletionGeneration, ledger: ledger(fixture))
        XCTAssertEqual(fixture.storage.writeCount, 0)

        let relaunched = await fixture.makeLoadedTuberose()

        XCTAssertEqual(relaunched.tokens, [])
        XCTAssertNil(fixture.storage.local[splatoon2])
        XCTAssertEqual(fixture.storage.writeCount, 0)
        XCTAssertNotNil(ledger(fixture).deletionDates[splatoon2])
        XCTAssertEqual(ledger(fixture).pendingDeletions, [])
    }

    func testTheRecordsOfATokenRemovedByAStoppedProcessDoNotRestoreIt() async throws {
        let (fixture, _) = try interrupted()
        try fixture.insertSplatoon2Record(session: "one")
        let relaunched = fixture.makeTuberose()

        try await relaunched.refreshTokensFromRecords()

        XCTAssertEqual(relaunched.tokens, [])
        XCTAssertNil(fixture.storage.local[splatoon2])
    }

    func testAnIntentThatCannotBeSettledKeepsTheSyncedCopyAndTheRecordsOut() async throws {
        let (fixture, _) = try interrupted()
        fixture.storage.readErrorHosts = [splatoon2]
        try fixture.insertSplatoon2Record(session: "one")
        let relaunched = fixture.makeTuberose()

        await assertThrowsErrorAsync { try await relaunched.refreshTokensFromRecords() }

        XCTAssertEqual(relaunched.tokens, [])
        XCTAssertEqual(fixture.storage.writeCount, 0)
        XCTAssertEqual(ledger(fixture).pendingDeletions, [splatoon2])
    }

    func testAnIntentForATokenStillStoredIsWithdrawn() async throws {
        let (fixture, _) = try interrupted()
        let stored = try TokenFixture.token(host: splatoon2, accessToken: "stored")
        fixture.storage.local[splatoon2] = stored

        let relaunched = await fixture.makeLoadedTuberose()

        XCTAssertEqual(relaunched.tokens, [stored])
        XCTAssertNil(ledger(fixture).deletionDates[splatoon2])
        XCTAssertEqual(ledger(fixture).pendingDeletions, [])
    }

    func testTheIntentIsListedBeforeTheTokenIsRemovedAndWithdrawnAfter() async throws {
        let fixture = try TuberoseFixture(testCase: self)
        fixture.storage.local[splatoon2] = try TokenFixture.token(host: splatoon2)
        let tuberose = await fixture.makeLoadedTuberose()
        let (ledger, host) = (ledger(fixture), splatoon2)
        let wasListed = OSAllocatedUnfairLock(initialState: false)
        fixture.storage.onDelete = { _ in
            let isListed = ledger.pendingDeletions.contains(host) && ledger.deletionDates[host] == nil
            wasListed.withLock { $0 = isListed }
        }

        try await tuberose.deleteToken(forHost: splatoon2)

        XCTAssertTrue(wasListed.withLock { $0 })
        XCTAssertNotNil(ledger.deletionDates[splatoon2])
        XCTAssertEqual(ledger.pendingDeletions, [])
    }

    func testAFailedRemovalWithdrawsTheIntent() async throws {
        let fixture = try TuberoseFixture(testCase: self)
        let stored = try TokenFixture.token(host: splatoon2)
        fixture.storage.local[splatoon2] = stored
        fixture.storage.deleteErrorHosts = [splatoon2]
        let tuberose = await fixture.makeLoadedTuberose()

        await assertThrowsErrorAsync { try await tuberose.deleteToken(forHost: splatoon2) }

        XCTAssertEqual(tuberose.tokens, [stored])
        XCTAssertNil(ledger(fixture).deletionDates[splatoon2])
        XCTAssertEqual(ledger(fixture).pendingDeletions, [])
    }
}
