//
//  HistoryLockContentionTests.swift
//  InterceptorTests
//
//  A holder that keeps the history lock never holds up the app without bound.
//

@testable import Interceptor
@testable import Mudmouth
import os
import SwiftData
import UIKit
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

        XCTAssertThrowsError(try HistoryEraser.deleteAll(
            in: fixture.container, lockURL: fixture.lockURL, lockTimeout: 0.3, epochURL: fixture.epochURL,
        )) {
            XCTAssertEqual($0 as? SharedStoreLockError, .lockTimeout)
        }

        XCTAssertGreaterThanOrEqual(ContinuousClock.now - started, .milliseconds(300))
        XCTAssertLessThan(ContinuousClock.now - started, .seconds(4))
        XCTAssertEqual(try count(Record.self, in: fixture), recorded)
    }

    /// A reset waits for the same lock, and that wait must not be on the main actor.
    func testAResetWaitingForTheLockLeavesTheMainActorFree() async throws {
        let fixture = try TuberoseFixture(testCase: self)
        let directory = URL.temporaryDirectory.appending(path: "reset-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        // Stands in for a store that cannot be opened until it is erased.
        let storeURL = directory.appending(path: "Mudmouth.sqlite")
        try Data("damaged".utf8).write(to: storeURL)
        let lockURL = try SharedStoreLock.defaultURL(findDirectory: { directory })
        let descriptor = open(lockURL.path, O_CREAT | O_RDWR, 0o600)
        defer { close(descriptor) }
        XCTAssertEqual(flock(descriptor, LOCK_EX | LOCK_NB), 0)
        let entered = expectation(description: "The store is being erased")
        let failures = fixture.failures.source
        let storage = HistoryStorage(
            open: { [container = fixture.container] in
                if FileManager.default.fileExists(atPath: storeURL.path) { throw CocoaError(.fileReadCorruptFile) }
                return container
            },
            reset: { session in
                try await HistoryStorage.erasePersistedStore(in: session) { _ in
                    XCTAssertFalse(Thread.isMainThread)
                    entered.fulfill()
                    try ModelContainer.resetSharedStore(in: SharedContainerCache(), directory: directory)
                }
            },
            failures: failures,
            stopCapture: {},
            erasures: fixture.makeErasureLedger(),
            checkVPNStatus: { .status(.disconnected) },
        )
        await storage.waitForOpen()
        let began = ContinuousClock.now

        let resetting = Task { await storage.reset() }
        await fulfillment(of: [entered], timeout: 10)
        // Into the wait for the lock, which lasts 5 seconds.
        try await Task.sleep(for: .milliseconds(200))

        XCTAssertLessThan(ContinuousClock.now - began, .seconds(2), "The main actor is not held up by the wait")
        XCTAssertEqual(storage.state, .resetting)
        let second = await storage.reset()
        XCTAssertEqual(second, .refused)
        XCTAssertTrue(FileManager.default.fileExists(atPath: storeURL.path), "Nothing is deleted without the lock")
        XCTAssertEqual(fixture.failures.clears, 0)

        flock(descriptor, LOCK_UN)
        let result = await resetting.value

        XCTAssertEqual(result, .completed)
        XCTAssertFalse(FileManager.default.fileExists(atPath: storeURL.path))
        XCTAssertEqual(fixture.failures.clears, 1)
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
            epochURL: fixture.epochURL,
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

    /// The margin kept before the background time runs out holds during the wait for the lock too.
    func testTimeRunningShortDuringTheWaitForTheLockBeginsNoTransaction() async throws {
        let fixture = try TuberoseFixture(testCase: self)
        try fixture.insertSplatoon2Record(session: "one")
        let recorded = try count(Record.self, in: fixture)
        let (container, lockURL, epochURL) = (fixture.container, fixture.lockURL, fixture.epochURL)
        let descriptor = open(lockURL.path, O_CREAT | O_RDWR, 0o600)
        defer { close(descriptor) }
        XCTAssertEqual(flock(descriptor, LOCK_EX | LOCK_NB), 0)
        let remaining = OSAllocatedUnfairLock(initialState: HistoryEraser.backgroundTimeMargin + 1)
        let (asked, saves) = (Counter(), Counter())
        let deletion = Task.detached {
            try HistoryEraser.deleteAll(
                in: container, lockURL: lockURL, epochURL: epochURL,
                save: { context in
                    saves.increment()
                    try context.save()
                },
                remainingTime: {
                    asked.increment()
                    return remaining.withLock { $0 }
                },
            )
        }
        // The first is asked before the wait; a later one means the lock is being waited for.
        let began = ContinuousClock.now
        while asked.value < 3, ContinuousClock.now - began < .seconds(2) {
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertGreaterThanOrEqual(asked.value, 3)

        remaining.withLock { $0 = HistoryEraser.backgroundTimeMargin - 1 }
        flock(descriptor, LOCK_UN)

        await assertThrowsErrorAsync { try await deletion.value } verify: {
            XCTAssertTrue($0 is HistoryEraser.Interrupted, "\($0)")
        }
        XCTAssertEqual(saves.value, 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: epochURL.path), "The transaction body never ran")
        XCTAssertEqual(try count(Record.self, in: fixture), recorded)
    }

    /// As above, when the time runs short between the last attempt to take the lock and the transaction.
    func testTimeRunningShortOnceTheLockIsTakenBeginsNoTransaction() throws {
        let fixture = try TuberoseFixture(testCase: self)
        try fixture.insertSplatoon2Record(session: "one")
        let lockURL = fixture.lockURL
        var saves = 0

        XCTAssertThrowsError(try HistoryEraser.deleteAll(
            in: fixture.container, lockURL: lockURL, epochURL: fixture.epochURL,
            save: { context in
                saves += 1
                try context.save()
            },
            remainingTime: { self.isHeld(lockURL) ? HistoryEraser.backgroundTimeMargin - 1 : .greatestFiniteMagnitude },
        )) {
            XCTAssertTrue($0 is HistoryEraser.Interrupted)
        }

        XCTAssertEqual(saves, 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.epochURL.path))
    }

    /// UIKit requires the task to be ended inside its expiration handler, while the deletion may still be waiting.
    func testABackgroundExpirationEndsTheTaskAtOnceAndAbandonsTheWaitForTheLock() async throws {
        let fixture = try TuberoseFixture(testCase: self)
        try fixture.insertSplatoon2Record(session: "one")
        let recorded = try count(Record.self, in: fixture)
        // The lock timeout stays at its default, so that only the expiration can end the wait early.
        let tuberose = fixture.makeTuberose()
        let backgroundTask = FakeBackgroundTask()
        tuberose.backgroundTasks = backgroundTask.source
        try holdLock(at: fixture.lockURL)
        let deletion = Task { try await tuberose.clearAllHistory(in: fixture.context) }
        let began = ContinuousClock.now
        while backgroundTask.expire == nil, ContinuousClock.now - began < .seconds(2) {
            try await Task.sleep(for: .milliseconds(5))
        }
        let expire = try XCTUnwrap(backgroundTask.expire)
        // Long enough for the deletion to be waiting for the lock.
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(backgroundTask.ended, [])
        let expired = ContinuousClock.now

        expire()

        XCTAssertEqual(backgroundTask.ended, [backgroundTask.identifier], "Ended inside the expiration handler")
        await assertThrowsErrorAsync { try await deletion.value } verify: {
            XCTAssertTrue($0 is HistoryEraser.Interrupted, "\($0)")
        }
        XCTAssertLessThan(ContinuousClock.now - expired, .seconds(1))
        XCTAssertEqual(backgroundTask.ended, [backgroundTask.identifier], "Not ended again")
        XCTAssertEqual(try count(Record.self, in: fixture), recorded)
    }

    /// Records of older versions are read one hold each, so a stuck holder must end the load at the first one.
    func testAListOfOlderRecordsGivesUpOnAStuckLockOnceAndWritesNothing() throws {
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

        XCTAssertThrowsError(try RecordSummary.load(
            host: group.host, in: fixture.container, lockURL: fixture.lockURL, lockTimeout: 1,
        )) {
            XCTAssertEqual($0 as? SharedStoreLockError, .lockTimeout)
        }

        XCTAssertLessThan(ContinuousClock.now - started, .seconds(2), "One wait, not one per record")
        let stored = try ModelContext(fixture.container).fetch(FetchDescriptor<Record>())
        XCTAssertTrue(stored.allSatisfy { $0.cachedStatusCode == nil }, "Nothing is written without the lock")
    }
}

/// Background time that the test runs out.
@MainActor
private final class FakeBackgroundTask {
    let identifier = UIBackgroundTaskIdentifier(rawValue: 42)
    private(set) var expire: (@MainActor @Sendable () -> Void)?
    private(set) var ended: [UIBackgroundTaskIdentifier] = []

    var source: BackgroundTaskSource {
        BackgroundTaskSource(
            begin: { _, expiration in
                self.expire = expiration
                return self.identifier
            },
            end: { self.ended.append($0) },
        )
    }
}
