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
