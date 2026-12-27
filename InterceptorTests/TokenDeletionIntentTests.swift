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
        TokenDeletionLedger(defaults: fixture.consentStore, journal: fixture.tokenDeletionJournal)
    }

    /// The local token is gone, the intent is listed and no date was written. An old version's synced copy is left.
    private func interrupted() throws -> (fixture: TuberoseFixture, synced: AccessToken) {
        let fixture = try TuberoseFixture(testCase: self)
        let synced = try TokenFixture.token(host: splatoon2, accessToken: "synced")
        fixture.storage.legacy[splatoon2] = synced
        try ledger(fixture).recordIntent(splatoon2)
        return (fixture, synced)
    }

    func testNeitherDisplayNorMigrationRestoresATokenAfterARemovalThatWasNeverNoted() async throws {
        let (fixture, synced) = try interrupted()
        let worker = TokenKeychainWorker(storage: fixture.storage)
        await worker.migrate(
            [splatoon2: synced], after: worker.deletionGeneration, consent: worker.consentGeneration, ledger: ledger(fixture),
        )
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
        XCTAssertEqual(ledger(fixture).deletedDigests, [:])
        XCTAssertFalse(ledger(fixture).isDeleted(stored, forHost: splatoon2))
    }
}

/// Nothing is removed without its intent on disk, and the intent stays until the removal is.
extension TokenDeletionIntentTests {
    func testNothingIsRemovedWhenTheIntentCannotBeRecorded() async throws {
        let fixture = try TuberoseFixture(testCase: self)
        let stored = try TokenFixture.token(host: splatoon2, accessToken: "stored")
        fixture.storage.local[splatoon2] = stored
        fixture.storage.legacy[splatoon2] = try TokenFixture.token(host: splatoon2, accessToken: "synced")
        let tuberose = await fixture.makeLoadedTuberose()
        tuberose.tokenDeletionJournal.write = { _, _ in throw CocoaError(.fileWriteOutOfSpace) }

        let succeeded = await tuberose.deleteStoredToken(forHost: splatoon2)

        XCTAssertFalse(succeeded)
        XCTAssertNotEqual(String(localized: "TOKEN_DELETION_NOT_RECORDED"), "TOKEN_DELETION_NOT_RECORDED")
        XCTAssertEqual(fixture.storage.deleteCount, 0)
        XCTAssertEqual(fixture.storage.writeCount, 0)
        XCTAssertEqual(fixture.storage.local[splatoon2], stored)
        XCTAssertEqual(tuberose.tokens, [stored])
        let title = DataErasureFailure.Part.tokens.title
        let message = "\(title) (\(splatoon2)): \(TokenDeletionNotRecorded().localizedDescription)"
        XCTAssertEqual(tuberose.pendingTokenErasures.map(\.message), [message])

        let relaunched = await fixture.makeLoadedTuberose()

        XCTAssertEqual(relaunched.tokens, [stored])
        XCTAssertNil(ledger(fixture).deletionDates[splatoon2])
        XCTAssertEqual(ledger(fixture).pendingDeletions, [])
        XCTAssertEqual(ledger(fixture).deletedDigests, [:])
    }

    func testTheIntentOutlivesARemovalWhoseCompletionCannotBeRecorded() async throws {
        let fixture = try TuberoseFixture(testCase: self)
        fixture.storage.local[splatoon2] = try TokenFixture.token(host: splatoon2, accessToken: "stored")
        fixture.storage.legacy[splatoon2] = try TokenFixture.token(host: splatoon2, accessToken: "synced")
        let tuberose = await fixture.makeLoadedTuberose()
        let writes = Counter()
        let write = tuberose.tokenDeletionJournal.write
        // The intent is written, the completion is not.
        tuberose.tokenDeletionJournal.write = { data, url in
            guard writes.increment() == 1 else { throw CocoaError(.fileWriteOutOfSpace) }
            try write(data, url)
        }

        try await tuberose.deleteToken(forHost: splatoon2)

        XCTAssertNil(fixture.storage.local[splatoon2])
        XCTAssertEqual(tuberose.tokens, [])
        XCTAssertEqual(ledger(fixture).pendingDeletions, [splatoon2])
        // Nothing is noted of a deletion the journal has not taken.
        XCTAssertNil(fixture.consentStore.object(forKey: "TokenDeletionDates"))
        XCTAssertNil(fixture.consentStore.object(forKey: "DeletedTokenDigests"))

        let relaunched = await fixture.makeLoadedTuberose()

        XCTAssertEqual(relaunched.tokens, [])
        XCTAssertEqual(fixture.storage.writeCount, 0)
        XCTAssertEqual(ledger(fixture).pendingDeletions, [])
        XCTAssertNotNil(ledger(fixture).deletionDates[splatoon2])
    }

    func testACompletedDeletionOutlivesTheLossOfTheDefaults() async throws {
        let fixture = try TuberoseFixture(testCase: self)
        fixture.storage.local[splatoon2] = try TokenFixture.token(host: splatoon2, accessToken: "stored")
        fixture.storage.legacy[splatoon2] = try TokenFixture.token(host: splatoon2, accessToken: "synced")
        let tuberose = await fixture.makeLoadedTuberose()
        try await tuberose.deleteToken(forHost: splatoon2)

        fixture.consentStore.removeObject(forKey: "TokenDeletionDates")
        let relaunched = await fixture.makeLoadedTuberose()

        XCTAssertEqual(relaunched.tokens, [])
        XCTAssertEqual(fixture.storage.writeCount, 0)
    }

    func testADamagedJournalRestoresNoSyncedCopyAndKeepsAStoredToken() async throws {
        let fixture = try TuberoseFixture(testCase: self)
        let smash = "app.smashbros.nintendo.net"
        let stored = try TokenFixture.token(host: smash, accessToken: "stored")
        fixture.storage.local[smash] = stored
        fixture.storage.legacy[splatoon2] = try TokenFixture.token(host: splatoon2, accessToken: "synced")
        try Data("damaged".utf8).write(to: fixture.tokenDeletionJournal.url)

        let relaunched = await fixture.makeLoadedTuberose()

        XCTAssertEqual(relaunched.tokens, [stored])
        XCTAssertEqual(fixture.storage.writeCount, 0)
        XCTAssertEqual(ledger(fixture).pendingDeletions, [], "Repaired once settled")
    }
}

/// A deletion that is not settled yet, or is settled while a scan is under way.
extension TokenDeletionIntentTests {
    private func result(host: String, accessToken: String) throws -> TokenRecordScanner.Result {
        let token = try TokenFixture.token(host: host, accessToken: accessToken)
        return TokenRecordScanner.Result(host: host, newest: .now, match: .init(token: token, capturedAt: .now))
    }

    func testSettlingADeletionMakesWhatWasFoundBeforeItStale() async throws {
        let (fixture, _) = try interrupted()
        fixture.storage.readErrorHosts = [splatoon2]
        let worker = TokenKeychainWorker(storage: fixture.storage)
        let before = worker.deletionGeneration

        let unsettled = await worker.settleDeletions(ledger: ledger(fixture))

        XCTAssertEqual(unsettled, [splatoon2])
        XCTAssertEqual(worker.deletionGeneration, before, "Nothing was established")

        fixture.storage.readErrorHosts = []
        _ = await worker.read([splatoon2], ledger: ledger(fixture))

        XCTAssertEqual(ledger(fixture).pendingDeletions, [])
        XCTAssertNotEqual(worker.deletionGeneration, before)
        let outcome = try await worker.store(
            [result(host: splatoon2, accessToken: "old")], after: before, consent: worker.consentGeneration,
            ledger: ledger(fixture),
        )
        XCTAssertEqual(outcome.handled, [])
        XCTAssertEqual(fixture.storage.writeCount, 0)
    }

    func testAScanUnderWayWhileADeletionIsSettledIsNotApplied() async throws {
        let (fixture, _) = try interrupted()
        fixture.storage.readErrorHosts = [splatoon2]
        let tuberose = fixture.makeTuberose()
        await tuberose.storedTokenLoad?.value
        let gate = MainActorGate()
        // The deleted token as a scan that missed the exclusion would return it, and one of a host never deleted.
        let found = try [
            result(host: splatoon2, accessToken: "old"),
            result(host: "app.smashbros.nintendo.net", accessToken: "smash"),
        ]
        let excluded = OSAllocatedUnfairLock<Set<String>>(initialState: [])
        tuberose.scanTokens = { _, _, _, exclusions, _ in
            excluded.withLock { $0 = exclusions.hosts }
            await gate.wait()
            return found
        }
        let refresh = Task { await tuberose.refreshTokens() }
        await gate.entered()
        XCTAssertEqual(excluded.withLock { $0 }, [splatoon2])
        XCTAssertEqual(ledger(fixture).pendingDeletions, [splatoon2])

        // Another read succeeds and settles the deletion while the scan is in flight.
        fixture.storage.readErrorHosts = []
        try await tuberose.loadStoredTokens()
        XCTAssertNotNil(ledger(fixture).deletionDates[splatoon2])
        XCTAssertEqual(ledger(fixture).pendingDeletions, [])
        gate.open()
        await refresh.value

        XCTAssertEqual(fixture.storage.writeCount, 0, "The whole scan is stale")
        XCTAssertEqual(tuberose.tokens, [])
    }

    func testWhatAScanReturnsForAnUnsettledHostIsDropped() async throws {
        let (fixture, _) = try interrupted()
        fixture.storage.readErrorHosts = [splatoon2]
        let tuberose = fixture.makeTuberose()
        await tuberose.storedTokenLoad?.value
        let smash = "app.smashbros.nintendo.net"
        let found = try [result(host: splatoon2, accessToken: "old"), result(host: smash, accessToken: "smash")]
        tuberose.scanTokens = { _, _, _, _, _ in found }

        await assertThrowsErrorAsync { try await tuberose.refreshTokensFromRecords() }

        XCTAssertNil(fixture.storage.local[splatoon2])
        XCTAssertEqual(tuberose.tokens.map(\.host), [smash])
        XCTAssertNil(tuberose.lastProcessedRecordDate[splatoon2], "Looked at again once settled")
    }

    func testTheRecordsOfAnExcludedHostAreNotScanned() throws {
        let fixture = try TuberoseFixture(testCase: self)
        try fixture.insertSplatoon2Record(session: "one")
        var exclusions = TokenRecordScanner.Exclusions()
        exclusions.hosts = [splatoon2]

        let results = try TokenRecordScanner.scan(
            [splatoon2], in: fixture.container, after: [:], paths: [:], excluding: exclusions, lockURL: fixture.lockURL,
        )

        XCTAssertEqual(results.map(\.host), [])
    }
}

/// The journal reaches the disk at once, the defaults only later: a process stopped in between leaves older ones.
extension TokenDeletionIntentTests {
    private static let ledgerKeys = [
        "TokenDeletionDates", "ExcludedTokenRecordIDs", "ExcludedTokenRecordGenerations", "DeletedTokenDigests",
    ]

    func testOlderDefaultsDoNotRestoreATokenDeletedSince() async throws {
        let fixture = try TuberoseFixture(testCase: self)
        fixture.storage.local[splatoon2] = try TokenFixture.token(host: splatoon2, accessToken: "first")
        let tuberose = await fixture.makeLoadedTuberose()
        try await tuberose.deleteToken(forHost: splatoon2)
        try await tuberose.refreshTokensFromRecords()
        XCTAssertEqual(ledger(fixture).excludedRecordIDs(forHost: splatoon2), [])
        try fixture.insertSplatoon2Record(session: "second")
        try await tuberose.refreshTokensFromRecords()
        let second = try XCTUnwrap(fixture.storage.local[splatoon2])
        XCTAssertEqual(second.accessToken, "second")
        let older = Self.ledgerKeys.map { (key: $0, value: fixture.consentStore.object(forKey: $0)) }

        // No list is made, which could otherwise be written after the older defaults are back.
        try await tuberose.clearAllStoredTokens(listingExcludedRecords: false)
        for (key, value) in older {
            fixture.consentStore.set(value, forKey: key)
        }
        let writes = fixture.storage.writeCount

        XCTAssertEqual(fixture.consentStore.dictionary(forKey: "ExcludedTokenRecordIDs")?[splatoon2] as? [String], [])
        XCTAssertNil(ledger(fixture).excludedRecordIDs(forHost: splatoon2), "Made before the second deletion")
        XCTAssertTrue(ledger(fixture).isDeleted(second, forHost: splatoon2))

        let relaunched = await fixture.makeLoadedTuberose()
        await relaunched.refreshTokens()

        XCTAssertNil(relaunched.tokenRefreshError)
        XCTAssertEqual(relaunched.tokens, [])
        XCTAssertNil(fixture.storage.local[splatoon2])
        XCTAssertEqual(fixture.storage.writeCount, writes)
        XCTAssertEqual(ledger(fixture).excludedRecordIDs(forHost: splatoon2)?.count, 1)
    }

    func testTheDigestOutlivesAProcessStoppedRightAfterTheRemoval() async throws {
        let fixture = try TuberoseFixture(testCase: self)
        let stored = try TokenFixture.token(host: splatoon2, accessToken: "stored")
        fixture.storage.local[splatoon2] = stored
        let tuberose = await fixture.makeLoadedTuberose()
        let (ledger, host) = (ledger(fixture), splatoon2)
        let wasJournaled = OSAllocatedUnfairLock(initialState: false)
        fixture.storage.onDelete = { _ in
            let isJournaled = ledger.journal.entries.provisionalDigests[host] == [TokenRecordScanner.digest(of: stored)]
            wasJournaled.withLock { $0 = isJournaled }
        }

        try await tuberose.deleteToken(forHost: splatoon2)

        XCTAssertTrue(wasJournaled.withLock { $0 })
        XCTAssertEqual(ledger.generation(forHost: splatoon2), 1)
        XCTAssertEqual(ledger.journal.entries.digests[splatoon2], [TokenRecordScanner.digest(of: stored)])
        XCTAssertEqual(ledger.journal.entries.provisionalDigests, [:])
    }

    func testAJournalWithoutGenerationsAndDigestsIsStillRead() throws {
        struct Earlier: Encodable {
            let pending: Set<String>
            let deleted: [String: Date]
        }
        let fixture = try TuberoseFixture(testCase: self)
        let smash = "app.smashbros.nintendo.net"
        let date = Date(timeIntervalSinceReferenceDate: 1_000)
        let earlier = Earlier(pending: [smash], deleted: [splatoon2: date])
        try PropertyListEncoder().encode(earlier).write(to: fixture.tokenDeletionJournal.url)

        let entries = fixture.tokenDeletionJournal.entries

        XCTAssertEqual(entries.pending, [smash])
        XCTAssertEqual(entries.deleted, [splatoon2: date])
        XCTAssertEqual(entries.generation, [:])
        XCTAssertEqual(entries.digests, [:])
        XCTAssertEqual(entries.provisionalDigests, [:])
        // No list an earlier version cached for it can be told to be made for that deletion.
        fixture.consentStore.set([splatoon2: [String]()], forKey: "ExcludedTokenRecordIDs")
        XCTAssertNil(ledger(fixture).excludedRecordIDs(forHost: splatoon2))
    }
}
