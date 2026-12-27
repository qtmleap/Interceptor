//
//  TokenDeletionJournalTests.swift
//  InterceptorTests
//
//  What the journal of an earlier version, an interrupted deletion or a failing disk leaves behind.
//

import Foundation
@testable import Interceptor
@testable import Mudmouth
import os
import XCTest

@MainActor
final class TokenDeletionJournalTests: XCTestCase {
    private let splatoon2 = "app.splatoon2.nintendo.net"

    private func ledger(_ fixture: TuberoseFixture) -> TokenDeletionLedger {
        TokenDeletionLedger(defaults: fixture.consentStore, journal: fixture.tokenDeletionJournal)
    }

    /// A deletion as noted before `generation` and `digests`, next to the empty list such a version cached.
    private func earlierDeletion() throws -> TuberoseFixture {
        struct Earlier: Encodable {
            let pending: Set<String>
            let deleted: [String: Date]
        }
        let fixture = try TuberoseFixture(testCase: self)
        let earlier = Earlier(pending: [], deleted: [splatoon2: Date(timeIntervalSinceReferenceDate: 1_000)])
        try PropertyListEncoder().encode(earlier).write(to: fixture.tokenDeletionJournal.url)
        fixture.consentStore.set([splatoon2: [String]()], forKey: "ExcludedTokenRecordIDs")
        try fixture.insertSplatoon2Record(session: "deleted")
        return fixture
    }

    func testAnUnversionedListIsRebuiltForADeletionOfAnEarlierJournal() async throws {
        let fixture = try earlierDeletion()
        XCTAssertNil(ledger(fixture).excludedRecordIDs(forHost: splatoon2))
        let tuberose = await fixture.makeLoadedTuberose()

        await tuberose.refreshTokens()

        XCTAssertNil(tuberose.tokenRefreshError)
        XCTAssertEqual(tuberose.tokens, [])
        XCTAssertEqual(fixture.storage.writeCount, 0)
        XCTAssertEqual(ledger(fixture).generation(forHost: splatoon2), 1)
        XCTAssertEqual(ledger(fixture).excludedRecordIDs(forHost: splatoon2)?.count, 1)

        // The rebuilt list is taken by the next launch: listed anew, this record would be left out too.
        try fixture.insertSplatoon2Record(session: "new")
        let relaunched = await fixture.makeLoadedTuberose()
        await relaunched.refreshTokens()

        XCTAssertNil(relaunched.tokenRefreshError)
        XCTAssertEqual(relaunched.tokens.map(\.accessToken), ["new"])
    }

    func testAnIntentInterruptedBeforeTheRemovalForgetsNothingOfTheStoredToken() async throws {
        let fixture = try TuberoseFixture(testCase: self)
        try fixture.insertSplatoon2Record(session: "older", capturedAt: .now.addingTimeInterval(-60))
        try fixture.insertSplatoon2Record(session: "live")
        try await fixture.makeTuberose().refreshTokensFromRecords()
        let live = try XCTUnwrap(fixture.storage.local[splatoon2])
        XCTAssertEqual(live.accessToken, "live")
        let writes = fixture.storage.writeCount
        // The process stops here, ahead of the Keychain.
        try ledger(fixture).recordIntent(splatoon2, of: [live])
        XCTAssertTrue(ledger(fixture).isDeleted(live, forHost: splatoon2))

        let relaunched = await fixture.makeLoadedTuberose()
        await relaunched.refreshTokens()

        XCTAssertNil(relaunched.tokenRefreshError)
        XCTAssertEqual(ledger(fixture).pendingDeletions, [])
        XCTAssertFalse(ledger(fixture).isDeleted(live, forHost: splatoon2))
        XCTAssertEqual(relaunched.tokens, [live])
        XCTAssertEqual(fixture.storage.local[splatoon2], live)
        XCTAssertEqual(fixture.storage.writeCount, writes)
    }

    func testAnIntentInterruptedAfterTheRemovalKeepsItsDigest() async throws {
        let fixture = try TuberoseFixture(testCase: self)
        let removed = try TokenFixture.token(host: splatoon2, accessToken: "removed")
        try ledger(fixture).recordIntent(splatoon2, of: [removed])

        _ = await fixture.makeLoadedTuberose()

        let entries = fixture.tokenDeletionJournal.entries
        XCTAssertEqual(entries.pending, [])
        XCTAssertEqual(entries.digests[splatoon2], [TokenRecordScanner.digest(of: removed)])
        XCTAssertEqual(entries.provisionalDigests, [:])
        XCTAssertTrue(ledger(fixture).isDeleted(removed, forHost: splatoon2))
    }

    func testAFailedRemovalKeepsTheDigestsOfTheUnsettledIntentBeforeIt() async throws {
        let fixture = try TuberoseFixture(testCase: self)
        let removed = try TokenFixture.token(host: splatoon2, accessToken: "removed")
        let stored = try TokenFixture.token(host: splatoon2, accessToken: "stored")
        try ledger(fixture).recordIntent(splatoon2, of: [removed])
        fixture.storage.local[splatoon2] = stored
        fixture.storage.deleteErrorHosts = [splatoon2]
        let worker = TokenKeychainWorker(storage: fixture.storage)

        let outcome = await worker.delete([splatoon2], shown: [], ledger: ledger(fixture))

        XCTAssertNotNil(outcome.failure)
        XCTAssertEqual(ledger(fixture).pendingDeletions, [splatoon2])
        XCTAssertTrue(ledger(fixture).isDeleted(removed, forHost: splatoon2))
        XCTAssertFalse(ledger(fixture).isDeleted(stored, forHost: splatoon2))
    }

    func testARebuiltListThatCannotBeCountedStopsTheScan() async throws {
        let fixture = try earlierDeletion()
        let tuberose = await fixture.makeLoadedTuberose()
        tuberose.tokenDeletionJournal.write = { _, _ in throw CocoaError(.fileWriteOutOfSpace) }

        await assertThrowsErrorAsync { try await tuberose.refreshTokensFromRecords() }

        XCTAssertEqual(tuberose.tokens, [])
        XCTAssertEqual(fixture.storage.writeCount, 0)
        XCTAssertNil(ledger(fixture).excludedRecordIDs(forHost: splatoon2))
    }

    func testAJournalThatOnlyCannotBeReadNowIsNotWrittenOver() throws {
        let fixture = try TuberoseFixture(testCase: self)
        var journal = fixture.tokenDeletionJournal
        try journal.update { $0.generation[splatoon2] = 3 }
        let written = try Data(contentsOf: journal.url)
        journal.read = { _ in throw CocoaError(.fileReadNoPermission) }

        XCTAssertThrowsError(try journal.update { $0.pending.insert(splatoon2) }) {
            XCTAssertEqual(($0 as? CocoaError)?.code, .fileReadNoPermission)
        }
        XCTAssertEqual(try Data(contentsOf: journal.url), written)
    }

    func testTheGenerationStartsOverRatherThanOverflow() throws {
        let fixture = try TuberoseFixture(testCase: self)
        let ledger = ledger(fixture)
        for (held, next) in [(Int.max, 1), (-5, 1), (7, 8)] {
            try fixture.tokenDeletionJournal.update { $0.generation[splatoon2] = held }
            XCTAssertEqual(ledger.generation(forHost: splatoon2), max(held, 0))

            try ledger.recordIntent(splatoon2)

            XCTAssertTrue(ledger.noteDeleted(splatoon2))
            XCTAssertEqual(ledger.generation(forHost: splatoon2), next, "\(held)")
        }
    }
}

/// A file that is damaged is repaired, and one that only cannot be read now changes nothing.
extension TokenDeletionJournalTests {
    private static let ledgerKeys = [
        "TokenDeletionDates", "ExcludedTokenRecordIDs", "ExcludedTokenRecordGenerations", "DeletedTokenDigests",
    ]

    /// Every byte of a written journal is overwritten in turn. For some of these Foundation throws an error of its own,
    /// which is not a `DecodingError`; returns one of those.
    private func damageEveryByte(of journal: TokenDeletionJournal) throws -> Data {
        try journal.update {
            $0.deleted[splatoon2] = .now
            $0.generation[splatoon2] = 1
        }
        let sound = try Data(contentsOf: journal.url)
        XCTAssertEqual(sound.prefix(6), Data("bplist".utf8))
        var foreign: Data?
        for index in sound.indices {
            for byte: UInt8 in [0x00, 0x7F, 0xFF] {
                var corrupt = sound
                corrupt[index] = byte
                do {
                    _ = try PropertyListDecoder().decode(TokenDeletionJournal.Entries.self, from: corrupt)
                } catch {
                    if !(error is DecodingError) { foreign = corrupt }
                    try corrupt.write(to: journal.url)
                    guard case .damaged = journal.load() else {
                        XCTFail("Byte \(index) set to \(byte) is not taken for damage: \(error)")
                        continue
                    }
                    XCTAssertNoThrow(try journal.update { _ in }, "\(index) \(byte)")
                    guard case .loaded = journal.load() else {
                        XCTFail("Byte \(index) set to \(byte) is not repaired")
                        continue
                    }
                }
            }
        }
        return try XCTUnwrap(foreign, "No corruption was reported by another error than DecodingError")
    }

    func testAJournalDamagedInAWayOnlyFoundationReportsIsRepaired() async throws {
        let fixture = try TuberoseFixture(testCase: self)
        let journal = fixture.tokenDeletionJournal
        let damaged = try damageEveryByte(of: journal)
        XCTAssertThrowsError(try PropertyListDecoder().decode(TokenDeletionJournal.Entries.self, from: damaged)) {
            XCTAssertFalse($0 is DecodingError, "\($0)")
        }
        try damaged.write(to: journal.url)
        let stored = try TokenFixture.token(host: splatoon2, accessToken: "stored")
        fixture.storage.local[splatoon2] = stored

        let relaunched = await fixture.makeLoadedTuberose()

        XCTAssertEqual(relaunched.tokens, [stored])
        guard case .loaded = journal.load() else { return XCTFail("Not repaired") }
        try damaged.write(to: journal.url)

        try await relaunched.deleteToken(forHost: splatoon2)

        XCTAssertNil(fixture.storage.local[splatoon2])
        XCTAssertNotNil(ledger(fixture).deletionDates[splatoon2])
        XCTAssertEqual(relaunched.tokens, [])
        try await relaunched.refreshTokensFromRecords()
        try fixture.insertSplatoon2Record(session: "new")
        try await relaunched.refreshTokensFromRecords()
        XCTAssertEqual(relaunched.tokens.map(\.accessToken), ["new"])
    }

    /// The defaults are older than the journal, so that only it knows of the deletion. Each read in turn fails, alone.
    func testNoSingleFailedReadBringsADeletedTokenBack() async throws {
        let fixture = try TuberoseFixture(testCase: self)
        // Only the list of records keeps the older one out; the digests know the other.
        try fixture.insertSplatoon2Record(session: "older", capturedAt: .now.addingTimeInterval(-60))
        try fixture.insertSplatoon2Record(session: "live")
        let tuberose = await fixture.makeLoadedTuberose()
        try await tuberose.refreshTokensFromRecords()
        XCTAssertEqual(fixture.storage.local[splatoon2]?.accessToken, "live")
        try await tuberose.deleteToken(forHost: splatoon2)
        try await tuberose.refreshTokensFromRecords()
        XCTAssertEqual(ledger(fixture).excludedRecordIDs(forHost: splatoon2)?.count, 2)
        fixture.consentStore.removeObject(forKey: "TokenDeletionDates")
        fixture.consentStore.removeObject(forKey: "DeletedTokenDigests")

        try await assertNoSingleFailedReadRestoresAToken(fixture)
    }

    /// The defaults hold the list made for the first deletion, which the second one outdated.
    func testNoSingleFailedReadTakesAnOutdatedListOfRecords() async throws {
        let fixture = try TuberoseFixture(testCase: self)
        try fixture.insertSplatoon2Record(session: "first")
        let tuberose = await fixture.makeLoadedTuberose()
        try await tuberose.refreshTokensFromRecords()
        try await tuberose.deleteToken(forHost: splatoon2)
        try await tuberose.refreshTokensFromRecords()
        // Only the list of records of the second deletion keeps this one out.
        try fixture.insertSplatoon2Record(session: "between", capturedAt: .now.addingTimeInterval(-60))
        try fixture.insertSplatoon2Record(session: "second")
        try await tuberose.refreshTokensFromRecords()
        XCTAssertEqual(fixture.storage.local[splatoon2]?.accessToken, "second")
        let older = Self.ledgerKeys.map { (key: $0, value: fixture.consentStore.object(forKey: $0)) }
        try await tuberose.clearAllStoredTokens(listingExcludedRecords: false)

        try await assertNoSingleFailedReadRestoresAToken(fixture) {
            // Again every time, as a refresh that completes lists the records anew.
            for (key, value) in older {
                fixture.consentStore.set(value, forKey: key)
            }
        }

        XCTAssertEqual(ledger(fixture).excludedRecordIDs(forHost: splatoon2)?.count, 3)
    }

    /// Launches and refreshes once for each read of the journal that this takes, failing that read alone.
    private func assertNoSingleFailedReadRestoresAToken(_ fixture: TuberoseFixture, prepare: () -> Void = {}) async throws {
        let synced = try TokenFixture.token(host: splatoon2, accessToken: "synced")
        fixture.storage.legacy[splatoon2] = synced
        let writes = fixture.storage.writeCount
        var failing = 0
        var hasFailed = true
        while hasFailed, failing < 50 {
            failing += 1
            prepare()
            let reads = OSAllocatedUnfairLock(initialState: 0)
            let relaunched = fixture.makeTuberose()
            relaunched.tokenDeletionJournal.read = { [failing] url in
                let read = reads.withLock { count in
                    count += 1
                    return count
                }
                if read == failing { throw CocoaError(.fileReadNoPermission) }
                return try Data(contentsOf: url)
            }
            await relaunched.storedTokenLoad?.value
            XCTAssertEqual(relaunched.tokens, [], "Read \(failing)")
            await relaunched.refreshTokens()

            XCTAssertEqual(relaunched.tokens, [], "Read \(failing)")
            XCTAssertNil(fixture.storage.local[splatoon2], "Read \(failing)")
            XCTAssertEqual(fixture.storage.writeCount, writes, "Read \(failing)")
            hasFailed = reads.withLock { $0 } >= failing
        }

        XCTAssertFalse(hasFailed)
        // The launch load, and more than one read for the refresh.
        XCTAssertGreaterThan(failing, 3)
        XCTAssertEqual(fixture.storage.legacy[splatoon2], synced)
    }

    func testAJournalThatCannotBeReadAtLaunchSettlesNothingAndDeletesNothing() async throws {
        let fixture = try TuberoseFixture(testCase: self)
        let journal = fixture.tokenDeletionJournal
        let smash = "app.smashbros.nintendo.net"
        let local = try TokenFixture.token(host: "api.lp1.av5ja.srv.nintendo.net", accessToken: "local")
        let synced = try TokenFixture.token(host: splatoon2, accessToken: "synced")
        fixture.storage.local[local.host] = local
        fixture.storage.legacy[splatoon2] = synced
        try fixture.insertSessionRecord(host: smash, cookie: "super_smash_session=scanned")
        let isReadable = OSAllocatedUnfairLock(initialState: false)
        let journalWrites = Counter()
        let tuberose = fixture.makeTuberose()
        // Ahead of the launch load, which starts once this test suspends.
        tuberose.tokenDeletionJournal.read = { url in
            guard isReadable.withLock({ $0 }) else { throw CocoaError(.fileReadNoPermission) }
            return try Data(contentsOf: url)
        }
        let write = journal.write
        tuberose.tokenDeletionJournal.write = { data, url in
            _ = journalWrites.increment()
            try write(data, url)
        }

        await tuberose.storedTokenLoad?.value

        XCTAssertEqual(tuberose.tokens, [local])
        XCTAssertEqual(tuberose.tokenRefreshError, TokenStorageUnreadable().localizedDescription)
        await assertThrowsErrorAsync { try await tuberose.refreshTokensFromRecords() }
        let unsettled = await tuberose.tokenKeychain.settleDeletions(ledger: tuberose.tokenLedger)
        XCTAssertEqual(unsettled, Set(Tuberose.tokenHosts))
        XCTAssertEqual(tuberose.tokens, [local])
        XCTAssertEqual(fixture.storage.writeCount, 0)
        XCTAssertEqual(journalWrites.value, 0, "Nothing was written to the journal")
        for key in Self.ledgerKeys {
            XCTAssertNil(fixture.consentStore.object(forKey: key), key)
        }

        isReadable.withLock { $0 = true }
        try await tuberose.refreshTokensFromRecords()

        XCTAssertNil(tuberose.tokenRefreshError)
        XCTAssertEqual(tuberose.tokens.map(\.accessToken), ["local", "synced", "scanned"])
        XCTAssertEqual(fixture.storage.local[splatoon2], synced)
        XCTAssertEqual(fixture.storage.legacy[splatoon2], synced)
        XCTAssertFalse(FileManager.default.fileExists(atPath: journal.url.path))
        for key in Self.ledgerKeys {
            XCTAssertNil(fixture.consentStore.object(forKey: key), key)
        }
        XCTAssertEqual(ledger(fixture).deletionDates, [:])
        XCTAssertEqual(Tuberose.tokenHosts.map { ledger(fixture).generation(forHost: $0) }, [0, 0, 0])
    }
}
