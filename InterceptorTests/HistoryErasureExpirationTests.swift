//
//  HistoryErasureExpirationTests.swift
//  InterceptorTests
//
//  What an erasure of the history does when its background time runs out, or is never given.
//

@testable import Interceptor
@testable import Mudmouth
import SwiftData
import UIKit
import XCTest

@MainActor
final class HistoryErasureExpirationTests: XCTestCase {
    private var incomplete: String {
        String(localized: "HISTORY_ERASURE_INCOMPLETE")
    }

    private func makeFixture(records: Int) throws -> TuberoseFixture {
        let fixture = try TuberoseFixture(testCase: self)
        for index in 0 ..< records {
            try fixture.insertSplatoon2Record(session: "\(index)")
        }
        return fixture
    }

    private func count(in fixture: TuberoseFixture) throws -> Int {
        try ModelContext(fixture.container).fetchCount(FetchDescriptor<Record>())
    }

    /// What a Tuberose started afresh over the same preferences has to report.
    private func relaunched(_ fixture: TuberoseFixture) -> Tuberose {
        fixture.makeTuberose(observeLifecycle: true, notifications: NotificationCenter())
    }

    func testAnExpirationMidSaveIsAnsweredOnceTheLockIsReleasedAndTheErasureStaysReported() async throws {
        let fixture = try makeFixture(records: 10)
        let total = try count(in: fixture)
        XCTAssertGreaterThan(total, HistoryEraser.batchSize, "More than one batch")
        let lockURL = fixture.lockURL
        let task = ControlledBackgroundTask(isHeld: { Self.isHeld(lockURL) })
        let tuberose = fixture.makeTuberose()
        tuberose.backgroundTasks = task.source
        let saves = Counter()
        tuberose.historySave = { context in
            // The first one only looks up what there is; the second holds the first batch.
            if saves.increment() == 2 {
                DispatchQueue.main.async { MainActor.assumeIsolated { task.expire() } }
                Thread.sleep(forTimeInterval: 0.3)
            }
            try context.save()
        }

        await assertThrowsErrorAsync { try await tuberose.clearAllHistory(in: fixture.context) } verify: {
            XCTAssertTrue($0 is HistoryEraser.Interrupted, "\($0)")
        }

        XCTAssertEqual(task.heldWhenEnded, [false], "Ended once, after the batch let go of the lock")
        XCTAssertEqual(saves.value, 2, "No further batch")
        XCTAssertEqual(try count(in: fixture), total - HistoryEraser.batchSize)
        XCTAssertTrue(tuberose.erasureMarker.isSet)

        tuberose.didBecomeActiveNotification()
        XCTAssertEqual(tuberose.pendingDataErasureError, incomplete)
        tuberose.pendingDataErasure = nil
        tuberose.didBecomeActiveNotification()
        XCTAssertNil(tuberose.pendingDataErasureError, "Once until the next launch")
        let next = relaunched(fixture)
        XCTAssertEqual(next.pendingDataErasureError, incomplete)

        next.pendingDataErasure = nil
        try await next.clearAllHistory(in: fixture.context)

        XCTAssertFalse(next.erasureMarker.isSet)
        XCTAssertEqual(try count(in: fixture), 0)
        XCTAssertNil(relaunched(fixture).pendingDataErasureError)
    }

    func testAnErasureStopsBeforeTheBackgroundTimeRunsOut() async throws {
        let fixture = try makeFixture(records: 1)
        let total = try count(in: fixture)
        let task = ControlledBackgroundTask()
        task.remaining = HistoryEraser.backgroundTimeMargin - 1
        let tuberose = fixture.makeTuberose()
        tuberose.backgroundTasks = task.source

        await assertThrowsErrorAsync { try await tuberose.clearAllHistory(in: fixture.context) } verify: {
            XCTAssertTrue($0 is HistoryEraser.Interrupted, "\($0)")
        }

        XCTAssertEqual(try count(in: fixture), total)
        XCTAssertTrue(tuberose.erasureMarker.isSet)
    }

    func testNoFurtherBatchBeginsOnceTheTimeLeftIsBelowTheMargin() throws {
        let fixture = try makeFixture(records: 3)
        let total = try count(in: fixture)
        var batches = 0

        XCTAssertThrowsError(try HistoryEraser.deleteAll(
            in: fixture.container, batchSize: 2, lockURL: fixture.lockURL, epochURL: fixture.epochURL,
            remainingTime: { batches == 0 ? .greatestFiniteMagnitude : 1 }, afterBatch: { batches += 1 },
        )) {
            XCTAssertTrue($0 is HistoryEraser.Interrupted)
        }

        XCTAssertEqual(batches, 1)
        XCTAssertEqual(try count(in: fixture), total - 2)
    }

    func testARefusedBackgroundTaskDeletesNothingAndIsNeverEnded() async throws {
        let fixture = try makeFixture(records: 1)
        let total = try count(in: fixture)
        let task = ControlledBackgroundTask()
        task.isRefusing = true
        let tuberose = fixture.makeTuberose()
        tuberose.backgroundTasks = task.source
        let saves = Counter()
        tuberose.historySave = { context in
            saves.increment()
            try context.save()
        }

        await assertThrowsErrorAsync { try await tuberose.clearAllHistory(in: fixture.context) } verify: {
            XCTAssertTrue($0 is HistoryEraser.Interrupted, "\($0)")
        }

        XCTAssertEqual(task.heldWhenEnded, [], "Nothing to end")
        XCTAssertEqual(saves.value, 0)
        XCTAssertEqual(try count(in: fixture), total)
        XCTAssertTrue(tuberose.erasureMarker.isSet)
    }

    func testARefusedTaskHasExpiredWhenItsHandleIsMade() {
        let task = ControlledBackgroundTask()
        task.isRefusing = true
        let expiration = GrantExpiration()

        let handle = BackgroundTaskHandle(task.source, name: "Test") { expiration.expire() }

        XCTAssertTrue(handle.wasRefused)
        XCTAssertTrue(expiration.isExpired)
        XCTAssertThrowsError(try expiration.step {}) { XCTAssertTrue($0 is CancellationError) }
        handle.endOnce()
        XCTAssertEqual(task.heldWhenEnded, [])
    }

    func testAnExpirationGivesUpWaitingForAStepThatNeverEnds() {
        let steps = ExpiringSteps()
        XCTAssertTrue(steps.enter())
        steps.expire()
        let started = ContinuousClock.now

        XCTAssertFalse(steps.waitUntilIdle(timeout: 0.1))

        XCTAssertGreaterThanOrEqual(ContinuousClock.now - started, .milliseconds(90))
        XCTAssertLessThan(ContinuousClock.now - started, .seconds(1))
        XCTAssertFalse(steps.enter())
        steps.leave()
        XCTAssertTrue(steps.waitUntilIdle(timeout: 0))
    }

    private nonisolated static func isHeld(_ url: URL) -> Bool {
        let descriptor = open(url.path, O_CREAT | O_RDWR, 0o600)
        defer { close(descriptor) }
        return flock(descriptor, LOCK_EX | LOCK_NB) != 0
    }
}

/// Background time that the test refuses, limits or runs out.
@MainActor
final class ControlledBackgroundTask {
    var isRefusing = false
    var remaining = TimeInterval.greatestFiniteMagnitude
    /// What `isHeld` said at each end of the task.
    private(set) var heldWhenEnded: [Bool] = []
    private var expiration: (@MainActor @Sendable () -> Void)?
    private let isHeld: @MainActor () -> Bool

    init(isHeld: @escaping @MainActor () -> Bool = { false }) {
        self.isHeld = isHeld
    }

    func expire() {
        expiration?()
    }

    var source: BackgroundTaskSource {
        BackgroundTaskSource(
            begin: { [self] _, expiration in
                self.expiration = expiration
                return isRefusing ? .invalid : UIBackgroundTaskIdentifier(rawValue: 7)
            },
            end: { [self] identifier in
                XCTAssertNotEqual(identifier, .invalid)
                heldWhenEnded.append(isHeld())
            },
            remainingTime: { [self] in remaining },
        )
    }
}

final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var stored = 0

    var value: Int {
        lock.withLock { stored }
    }

    @discardableResult
    func increment() -> Int {
        lock.withLock {
            stored += 1
            return stored
        }
    }
}
