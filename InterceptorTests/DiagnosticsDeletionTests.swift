//
//  DiagnosticsDeletionTests.swift
//  InterceptorTests
//
//  Deleting the plugin diagnostics alone outlives the recovery screen that starts it.
//

@testable import Interceptor
@testable import Mudmouth
import os
import SwiftData
import XCTest

@MainActor
final class DiagnosticsDeletionTests: XCTestCase {
    private struct OpenFailure: Error {}

    private func recordOutcome(in fixture: TuberoseFixture) {
        fixture.diagnostics.record(PluginDiagnosticSubject(host: "a.example.com", pluginID: nil), .executed)
        fixture.diagnostics.flush()
    }

    private var timeoutMessage: String {
        "\(DataErasureFailure.Part.diagnostics.title): \(SharedStoreLockError.lockTimeout.localizedDescription)"
    }

    func testADeletionThatSucceedsRaisesNoFailure() async throws {
        let fixture = try TuberoseFixture(testCase: self)
        let tuberose = fixture.makeTuberose()
        recordOutcome(in: fixture)

        let succeeded = await tuberose.deletePluginDiagnostics()

        XCTAssertTrue(succeeded)
        XCTAssertFalse(tuberose.isDeletingPluginDiagnostics)
        XCTAssertNil(tuberose.nextPendingError)
        XCTAssertTrue(fixture.diagnostics.entries().isEmpty)
    }

    func testAFailureAfterRecoveryCompletedIsKeptUntilAcknowledged() async throws {
        let failsToOpen = OSAllocatedUnfairLock(initialState: true)
        let fixture = try TuberoseFixture(testCase: self)
        let storage = HistoryStorage(open: { [container = fixture.container] in
            if failsToOpen.withLock({ $0 }) { throw OpenFailure() }
            return container
        })
        await storage.waitForOpen()
        let tuberose = fixture.makeTuberose(isStorageRecoveryActive: { storage.state != .ready })
        recordOutcome(in: fixture)
        try holdLock(at: XCTUnwrap(fixture.diagnostics.lockURL))

        let deletion = Task { await tuberose.deletePluginDiagnostics(timeout: 1) }
        let deadline = Date.now.addingTimeInterval(5)
        while !tuberose.isDeletingPluginDiagnostics, Date.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(tuberose.isDeletingPluginDiagnostics)
        let duplicate = await tuberose.deletePluginDiagnostics(timeout: 1)
        XCTAssertFalse(duplicate)

        failsToOpen.withLock { $0 = false }
        storage.retry()
        await storage.waitForOpen()
        XCTAssertEqual(storage.state, .ready)
        XCTAssertTrue(tuberose.isDeletingPluginDiagnostics, "Still in flight when the recovery screen goes away")
        XCTAssertNil(tuberose.nextPendingError, "The refused duplicate reports nothing")

        let succeeded = await deletion.value

        XCTAssertFalse(succeeded)
        XCTAssertFalse(tuberose.isDeletingPluginDiagnostics)
        let error = try XCTUnwrap(tuberose.nextPendingError)
        XCTAssertEqual(error.source, .diagnosticsErasure)
        XCTAssertEqual(error.message, timeoutMessage)
        tuberose.acknowledgePendingError(id: error.id)
        XCTAssertNil(tuberose.nextPendingError)
    }

    func testAFailureNeverReplacesAnUnacknowledgedOne() async throws {
        let fixture = try TuberoseFixture(testCase: self)
        let tuberose = fixture.makeTuberose()
        tuberose.pendingDataErasureError = "full deletion"
        recordOutcome(in: fixture)
        try holdLock(at: XCTUnwrap(fixture.diagnostics.lockURL))

        await tuberose.deletePluginDiagnostics(timeout: 0.2)

        XCTAssertEqual(tuberose.pendingDataErasureError, "full deletion")
        try tuberose.acknowledgePendingError(id: XCTUnwrap(tuberose.nextPendingError).id)
        XCTAssertEqual(tuberose.nextPendingError?.message, timeoutMessage)
    }
}

/// A deletion of the diagnostics alone is an erasure too: under background time, and marked until it succeeds.
extension DiagnosticsDeletionTests {
    private enum Deletion: CaseIterable {
        case standalone, withdrawal
    }

    private enum Trigger: CaseIterable {
        case expiration, shortOfTime
    }

    private var interrupted: String {
        "\(DataErasureFailure.Part.diagnostics.title): \(HistoryEraser.Interrupted().localizedDescription)"
    }

    /// Every file beside the lock.
    private func files(beside lockURL: URL) throws -> [String: Data] {
        let directory = lockURL.deletingLastPathComponent()
        let names = try FileManager.default.contentsOfDirectory(atPath: directory.path).filter { !$0.hasSuffix(".lock") }
        return try Dictionary(uniqueKeysWithValues: names.map { try ($0, Data(contentsOf: directory.appending(path: $0))) })
    }

    private func relaunched(_ fixture: TuberoseFixture) -> Tuberose {
        fixture.makeTuberose(observeLifecycle: true, notifications: NotificationCenter())
    }

    private func wait(until condition: () -> Bool) async throws {
        let began = ContinuousClock.now
        while !condition(), ContinuousClock.now - began < .seconds(3) {
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertTrue(condition())
    }

    func testRunningOutOfTimeEndsTheWaitOfAStandaloneDeletion() async throws {
        for trigger in Trigger.allCases {
            try await assertRunningOutOfTime(by: trigger, endsTheWaitOf: .standalone)
        }
    }

    func testRunningOutOfTimeEndsTheWaitOfAWithdrawal() async throws {
        for trigger in Trigger.allCases {
            try await assertRunningOutOfTime(by: trigger, endsTheWaitOf: .withdrawal)
        }
    }

    private func assertRunningOutOfTime(by trigger: Trigger, endsTheWaitOf deletion: Deletion) async throws {
        let fixture = try TuberoseFixture(testCase: self)
        fixture.vpn.status = .connected
        recordOutcome(in: fixture)
        let lockURL = try XCTUnwrap(fixture.diagnostics.lockURL)
        let written = try files(beside: lockURL)
        XCTAssertFalse(written.isEmpty)
        let task = ControlledBackgroundTask()
        let tuberose = fixture.makeTuberose(requestStop: { fixture.vpn.status = .disconnected })
        tuberose.backgroundTasks = task.source
        let descriptor = open(lockURL.path, O_CREAT | O_RDWR, 0o600)
        defer { close(descriptor) }
        XCTAssertEqual(flock(descriptor, LOCK_EX | LOCK_NB), 0)

        let erasing = Task {
            switch deletion {
                case .standalone: await tuberose.deletePluginDiagnostics()
                case .withdrawal: await tuberose.withdrawCaptureConsentAndWait {}.isComplete
            }
        }
        try await wait { tuberose.erasureMarker.isDiagnosticsSet }
        if deletion == .withdrawal {
            try await wait { fixture.vpn.status == .disconnected }
            XCTAssertFalse(tuberose.isConsentGranted, "Neither waits for the diagnostics")
        }
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(task.heldWhenEnded, [])
        let began = ContinuousClock.now
        switch trigger {
            case .expiration: task.expire()
            case .shortOfTime: task.remaining = HistoryEraser.backgroundTimeMargin - 1
        }
        let succeeded = await erasing.value

        XCTAssertFalse(succeeded, "\(trigger)")
        XCTAssertLessThan(ContinuousClock.now - began, .seconds(2), "\(trigger)")
        XCTAssertEqual(task.heldWhenEnded.count, 1, "\(trigger)")
        let message = deletion == .standalone ? tuberose.pendingDiagnosticsErasure?.message : tuberose.pendingWithdrawalError
        XCTAssertEqual(message, interrupted, "\(trigger)")
        tuberose.didBecomeActiveNotification()
        XCTAssertNil(tuberose.pendingDataErasureError, "Not on top of the failure that says so")
        flock(descriptor, LOCK_UN)
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(try files(beside: lockURL), written, "\(trigger)")

        let next = relaunched(fixture)
        XCTAssertNil(next.erasureMarker.scope)
        XCTAssertNotEqual(String(localized: "DIAGNOSTICS_ERASURE_INCOMPLETE"), "DIAGNOSTICS_ERASURE_INCOMPLETE")
        XCTAssertEqual(next.pendingDataErasureError, String(localized: "DIAGNOSTICS_ERASURE_INCOMPLETE"), "\(trigger)")
        let retried = await next.deletePluginDiagnostics()
        XCTAssertTrue(retried)
        XCTAssertFalse(next.erasureMarker.isSet)
        XCTAssertNil(relaunched(fixture).pendingDataErasureError)
    }

    func testTheHistoryAndTheDiagnosticsNeverSpeakForEachOther() throws {
        let fixture = try TuberoseFixture(testCase: self)
        let ledger = fixture.makeErasureLedger()
        ledger.finish(ledger.begin(.diagnostics), succeeded: false)
        ledger.finish(ledger.begin(.history), succeeded: true)
        XCTAssertNil(ledger.marker.scope)
        XCTAssertTrue(ledger.marker.isDiagnosticsSet)

        ledger.finish(ledger.begin(.history), succeeded: false)
        let both = [String(localized: "HISTORY_ERASURE_INCOMPLETE"), String(localized: "DIAGNOSTICS_ERASURE_INCOMPLETE")]
        XCTAssertEqual(relaunched(fixture).pendingDataErasureError, both.joined(separator: "\n"))
        ledger.finish(ledger.begin(.diagnostics), succeeded: true)
        XCTAssertEqual(ledger.marker.scope, .history)
        XCTAssertFalse(ledger.marker.isDiagnosticsSet)

        ledger.finish(ledger.begin(.diagnostics), succeeded: false)
        ledger.finish(ledger.begin(.allSavedData), succeeded: true)
        XCTAssertFalse(ledger.marker.isSet)
    }

    func testADiagnosticsErasureNeverNarrowsTheMarkOfAllSavedData() throws {
        let ledger = try TuberoseFixture(testCase: self).makeErasureLedger()
        ledger.finish(ledger.begin(.allSavedData), succeeded: false)

        ledger.finish(ledger.begin(.diagnostics), succeeded: false)
        XCTAssertEqual(ledger.marker.scope, .allSavedData)
        ledger.finish(ledger.begin(.diagnostics), succeeded: true)

        XCTAssertEqual(ledger.marker.scope, .allSavedData)
        XCTAssertFalse(ledger.marker.isDiagnosticsSet)
    }

    func testADiagnosticsFailureIsNotAnsweredByAFullErasureBegunBeforeIt() throws {
        let ledger = try TuberoseFixture(testCase: self).makeErasureLedger()
        let full = ledger.begin(.allSavedData)
        let diagnostics = ledger.begin(.diagnostics)

        ledger.finish(diagnostics, succeeded: false)
        ledger.finish(full, succeeded: true)

        XCTAssertNil(ledger.marker.scope)
        XCTAssertTrue(ledger.marker.isDiagnosticsSet)
    }
}
