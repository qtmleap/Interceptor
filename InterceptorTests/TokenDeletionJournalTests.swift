//
//  TokenDeletionJournalTests.swift
//  InterceptorTests
//
//  What the journal of an earlier version, an interrupted deletion or a failing disk leaves behind.
//

import Foundation
@testable import Interceptor
@testable import Mudmouth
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
