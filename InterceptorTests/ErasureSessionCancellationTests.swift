//
//  ErasureSessionCancellationTests.swift
//  InterceptorTests
//
//  An erasure that ran out of background time leaves nothing behind that would take a lock or change anything later.
//

import Foundation
@testable import Interceptor
@testable import Mudmouth
import SwiftData
import XCTest

@MainActor
final class ErasureSessionCancellationTests: XCTestCase {
    private let splatoon2 = "app.splatoon2.nintendo.net"

    private func listedIDs(_ fixture: TuberoseFixture) -> [String]? {
        (fixture.consentStore.dictionary(forKey: "ExcludedTokenRecordIDs") as? [String: [String]])?[splatoon2]
    }

    /// The lock at `url`, held as by the tunnel until the returned closure is called.
    private func takeLock(at url: URL) throws -> () -> Void {
        let descriptor = open(url.path, O_CREAT | O_RDWR, 0o600)
        XCTAssertGreaterThanOrEqual(descriptor, 0)
        XCTAssertEqual(flock(descriptor, LOCK_EX | LOCK_NB), 0)
        return { close(descriptor) }
    }

    private func wait(until condition: () -> Bool) async throws {
        let began = ContinuousClock.now
        while !condition(), ContinuousClock.now - began < .seconds(2) {
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertTrue(condition())
    }

    private func makeLoadedFixture() async throws -> (TuberoseFixture, Tuberose) {
        let fixture = try TuberoseFixture(testCase: self)
        try fixture.insertSplatoon2Record(session: "one")
        let tuberose = fixture.makeTuberose()
        try await tuberose.refreshTokensFromRecords()
        XCTAssertEqual(tuberose.tokens.map(\.accessToken), ["one"])
        return (fixture, tuberose)
    }

    func testAnErasureCutShortAfterTheTokensLeavesNoReaderWaitingForTheHistoryLock() async throws {
        let (fixture, tuberose) = try await makeLoadedFixture()
        let recorded = try ModelContext(fixture.container).fetchCount(FetchDescriptor<Record>())
        let task = ControlledBackgroundTask()
        tuberose.backgroundTasks = task.source
        let release = try takeLock(at: fixture.lockURL)
        let erasure = Task { try await tuberose.clearAllCapturedData(in: fixture.context) }
        try await wait { fixture.storage.local[splatoon2] == nil && fixture.failures.clears == 1 }
        // Long enough for the deletion of the history to be waiting for the lock.
        try await Task.sleep(for: .milliseconds(300))

        task.expire()
        await assertThrowsErrorAsync { try await erasure.value }
        release()
        // Far longer than a reader still waiting would take to get the lock and list the records.
        try await Task.sleep(for: .milliseconds(500))

        XCTAssertNil(listedIDs(fixture))
        XCTAssertTrue(tuberose.erasureMarker.isSet)
        XCTAssertEqual(try ModelContext(fixture.container).fetchCount(FetchDescriptor<Record>()), recorded)
        // The deleted token stays out: what is left is listed before it is scanned.
        try await tuberose.refreshTokensFromRecords()
        XCTAssertEqual(tuberose.tokens, [])
        XCTAssertEqual(listedIDs(fixture)?.count, 1)
    }

    func testWhatIsCapturedAfterAFullErasureIsNotLeftOut() async throws {
        let (fixture, tuberose) = try await makeLoadedFixture()

        try await tuberose.clearAllCapturedData(in: fixture.context)

        XCTAssertEqual(listedIDs(fixture), [])
        try fixture.insertSplatoon2Record(session: "new")
        try await tuberose.refreshTokensFromRecords()
        XCTAssertEqual(tuberose.tokens.map(\.accessToken), ["new"])
    }

    func testARecoveryResetWaitingForTheLockWhenTimeRunsOutErasesNothing() async throws {
        for trigger in Trigger.allCases {
            let fixture = try TuberoseFixture(testCase: self)
            let directory = try makeDirectory()
            let storeURL = directory.appending(path: "Mudmouth.sqlite")
            try Data("kept".utf8).write(to: storeURL)
            let task = ControlledBackgroundTask()
            let asked = Counter()
            let storage = HistoryStorage(
                open: { throw CocoaError(.fileReadCorruptFile) },
                reset: { session in
                    try await HistoryStorage.erasePersistedStore(in: session) { shouldCancel in
                        try ModelContainer.resetSharedStore(in: SharedContainerCache(), directory: directory) {
                            asked.increment()
                            return shouldCancel()
                        }
                    }
                },
                failures: fixture.failures.source,
                onPartialResetFailure: { XCTFail($0) },
                stopCapture: {},
                erasures: fixture.makeErasureLedger(),
                backgroundTasks: task.source,
                checkVPNStatus: { .status(.disconnected) },
                waiter: fixture.vpn.waiter,
            )
            await storage.waitForOpen()
            let release = try takeLock(at: directory.appending(path: "mudmouth-store.lock"))
            let reset = Task { await storage.reset() }
            try await wait { asked.value > 1 }

            try await runOutOfTime(task, by: trigger)
            release()
            let result = await reset.value

            XCTAssertEqual(result, .failed, "\(trigger)")
            XCTAssertEqual(storage.failure, HistoryEraser.Interrupted().localizedDescription, "\(trigger)")
            XCTAssertEqual(try Data(contentsOf: storeURL), Data("kept".utf8), "\(trigger)")
            XCTAssertFalse(FileManager.default.fileExists(atPath: HistoryErasureEpoch.url(in: directory).path), "\(trigger)")
            XCTAssertTrue(HistoryErasureMarker(defaults: fixture.preferences).isSet, "\(trigger)")
            XCTAssertEqual(fixture.failures.clears, 0, "\(trigger)")
        }
    }

    func testAFailureLogClearWaitingForTheLockWhenTimeRunsOutErasesNothing() async throws {
        for trigger in Trigger.allCases {
            let fixture = try TuberoseFixture(testCase: self)
            try fixture.insertSplatoon2Record(session: "one")
            let recorded = try ModelContext(fixture.container).fetchCount(FetchDescriptor<Record>())
            let directory = try makeDirectory()
            let log = CaptureFailureLog(directory: directory)
            XCTAssertTrue(try log.append(.init(host: "/kept", reason: "aborted")))
            let contents = try Data(contentsOf: log.fileURL)
            let suite = "InterceptorTests.\(UUID().uuidString)"
            addTeardownBlock { UserDefaults().removePersistentDomain(forName: suite) }
            try XCTUnwrap(UserDefaults(suiteName: suite)).set(Data("[]".utf8), forKey: ProxyRecorder.legacyFailuresKey)
            let asked = Counter()
            let source = CaptureFailureSource(recent: { [] }, clear: { shouldCancel in
                let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
                try ProxyRecorder.clearRecentFailures(in: log, defaults: defaults) {
                    asked.increment()
                    return shouldCancel()
                }
            })
            let task = ControlledBackgroundTask()
            let tuberose = fixture.makeTuberose(captureFailures: source)
            tuberose.backgroundTasks = task.source
            let release = try takeLock(at: directory.appending(path: "mudmouth-failures.lock"))
            let erasure = Task { try await tuberose.clearAllHistory(in: fixture.context) }
            try await wait { asked.value > 1 }

            try await runOutOfTime(task, by: trigger)
            release()
            await assertThrowsErrorAsync { try await erasure.value } verify: {
                XCTAssertTrue($0 is HistoryEraser.Interrupted, "\(trigger): \($0)")
            }

            XCTAssertEqual(try Data(contentsOf: log.fileURL), contents, "\(trigger)")
            XCTAssertNotNil(UserDefaults(suiteName: suite)?.object(forKey: ProxyRecorder.legacyFailuresKey), "\(trigger)")
            XCTAssertEqual(try ModelContext(fixture.container).fetchCount(FetchDescriptor<Record>()), recorded, "\(trigger)")
            XCTAssertTrue(tuberose.erasureMarker.isSet, "\(trigger)")
        }
    }

    private enum Trigger: CaseIterable {
        case expiration, shortOfTime
    }

    /// Returns after longer than an expiration waits for the steps under way, with the lock still held.
    private func runOutOfTime(_ task: ControlledBackgroundTask, by trigger: Trigger) async throws {
        switch trigger {
            case .expiration: task.expire()
            case .shortOfTime: task.remaining = HistoryEraser.backgroundTimeMargin - 1
        }
        try await Task.sleep(for: .seconds(ExpiringSteps.grace + 0.3))
    }

    private func makeDirectory() throws -> URL {
        let directory = URL.temporaryDirectory.appending(path: "Erasure-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        return directory
    }
}
