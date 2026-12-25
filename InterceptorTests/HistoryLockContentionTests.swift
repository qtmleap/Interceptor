//
//  HistoryLockContentionTests.swift
//  InterceptorTests
//
//  A holder that keeps the history lock never holds up the app without bound.
//

@testable import Interceptor
@testable import Mudmouth
import SwiftData
import XCTest

@MainActor
final class HistoryLockContentionTests: XCTestCase {
    private func count<Model: PersistentModel>(_: Model.Type, in fixture: TuberoseFixture) throws -> Int {
        try ModelContext(fixture.container).fetchCount(FetchDescriptor<Model>())
    }

    private func isHeld(_ url: URL) -> Bool {
        let descriptor = open(url.path, O_CREAT | O_RDWR, 0o600)
        defer { close(descriptor) }
        return flock(descriptor, LOCK_EX | LOCK_NB) != 0
    }

    func testAnErasureGivesUpOnALockThatStaysTaken() throws {
        let fixture = try TuberoseFixture(testCase: self)
        try fixture.insertSplatoon2Record(session: "one")
        let recorded = try count(Record.self, in: fixture)
        try holdLock(at: fixture.lockURL)
        let started = ContinuousClock.now

        XCTAssertThrowsError(try HistoryEraser.deleteAll(in: fixture.container, lockURL: fixture.lockURL, lockTimeout: 0.3)) {
            XCTAssertEqual($0 as? SharedStoreLockError, .lockTimeout)
        }

        XCTAssertGreaterThanOrEqual(ContinuousClock.now - started, .milliseconds(300))
        XCTAssertLessThan(ContinuousClock.now - started, .seconds(4))
        XCTAssertEqual(try count(Record.self, in: fixture), recorded)
    }

    func testADeletionOfSavedDataEndsAndUnblocksConsentWhileTheLockStaysTaken() async throws {
        let fixture = try TuberoseFixture(testCase: self)
        try fixture.insertSplatoon2Record(session: "one")
        let tuberose = fixture.makeTuberose()
        tuberose.historyLockTimeout = 0.3
        try holdLock(at: fixture.lockURL)
        let started = ContinuousClock.now

        let succeeded = await tuberose.deleteSavedData(in: fixture.context)

        XCTAssertLessThan(ContinuousClock.now - started, .seconds(4))
        XCTAssertFalse(succeeded)
        XCTAssertFalse(tuberose.isDeletingSavedData)
        XCTAssertFalse(tuberose.isConsentGrantBlocked)
        let message = try XCTUnwrap(tuberose.pendingDataErasureError)
        XCTAssertTrue(message.contains(String(localized: "DATA_ERASURE_PARTIAL")))
        let part = "\(DataErasureFailure.Part.history.title): \(SharedStoreLockError.lockTimeout.localizedDescription)"
        XCTAssertTrue(message.contains(part), message)
    }

    /// Background time can run out during the wait for the lock, after the check made before it.
    func testAnExpirationDuringTheWaitForTheLockDeletesNothing() throws {
        let fixture = try TuberoseFixture(testCase: self)
        try fixture.insertSplatoon2Record(session: "one")
        let recorded = try count(Record.self, in: fixture)
        let lockURL = fixture.lockURL
        var saves = 0

        XCTAssertThrowsError(try HistoryEraser.deleteAll(
            in: fixture.container,
            lockURL: lockURL,
            save: { context in
                saves += 1
                try context.save()
            },
            // Expired only once the lock of the first batch is held.
            shouldStop: { saves > 0 && self.isHeld(lockURL) },
        )) {
            XCTAssertTrue($0 is HistoryEraser.Interrupted)
        }

        XCTAssertEqual(saves, 1, "Only the list of what to delete was read")
        XCTAssertEqual(try count(Record.self, in: fixture), recorded)
        XCTAssertFalse(isHeld(lockURL))
    }

    func testAStatusBackfillWaitsForAStuckLockOnlyOnceAndStillLists() throws {
        let fixture = try TuberoseFixture(testCase: self)
        let group = try fixture.insertGroup { records in
            for record in records {
                record.cachedStatusCode = nil
                record.cachedStatusPhrase = nil
            }
        }
        XCTAssertGreaterThan(group.records.count, 2)
        try holdLock(at: fixture.lockURL)
        let started = ContinuousClock.now

        let summaries = try RecordSummary.load(host: group.host, in: fixture.container, lockURL: fixture.lockURL, lockTimeout: 1)

        XCTAssertLessThan(ContinuousClock.now - started, .seconds(2), "One wait, not one per record")
        XCTAssertEqual(summaries.count, group.records.count)
        let stored = try ModelContext(fixture.container).fetch(FetchDescriptor<Record>())
        XCTAssertTrue(stored.allSatisfy { $0.cachedStatusCode == nil }, "Nothing is written without the lock")
    }
}
