//
//  PendingRevocationStoreTests+Recovery.swift
//  InterceptorTests
//
//  What the controller records when a revocation fails, and when it takes the list for lost.
//

@testable import AutomationCore
import Foundation
@testable import Interceptor
import XCTest

extension PendingRevocationStoreTests {
    private func setReadable(_ readable: Bool) throws {
        try FileManager.default.setAttributes([.posixPermissions: readable ? 0o600 : 0o000],
                                              ofItemAtPath: XCTUnwrap(store.fileURL).path)
    }

    private func granted(_ setup: ActiveGrant) throws -> [String] {
        try setup.coordinator.state().activation.revisions.map(\.revisionID)
    }

    func testAListThatCannotBeReadForAWhileKeepsEveryGrant() async throws {
        let setup = try ActiveGrant(in: directory)
        try store.replace([])
        try setReadable(false)
        XCTAssertThrowsError(try store.load())
        let controller = try setup.controller(store: store, failing: SaveFailureSwitch())

        await controller.load()

        XCTAssertTrue(store.blocks(setup.revisionID), "nothing runs while it cannot be told")
        XCTAssertTrue(store.hasPending)
        XCTAssertTrue(controller.needsRevocationReconciliation)
        XCTAssertEqual(try granted(setup), [setup.revisionID])

        try setReadable(true)
        await controller.retryPendingRevocations()

        XCTAssertEqual(try granted(setup), [setup.revisionID])
        XCTAssertTrue(controller.isActive(setup.revisionID))
        XCTAssertFalse(controller.needsRevocationReconciliation)
        XCTAssertFalse(store.blocks(setup.revisionID))
    }

    /// The removal after a revocation cannot read the list, which flags it. The empty list this process holds is not it.
    func testAListThatWasNotReadIsNotOverwritten() async throws {
        let setup = try ActiveGrant(in: directory)
        try store.replace(["plugin|unread"])
        try setReadable(false)
        let controller = try setup.controller(store: store, failing: SaveFailureSwitch())
        await controller.load()

        let isRevoked = await controller.revokeActivation(id: setup.revisionID)
        XCTAssertTrue(isRevoked)
        XCTAssertTrue(store.hasWriteFailure)

        try setReadable(true)
        XCTAssertEqual(try store.load(), ["plugin|unread"])

        // The flag then calls for the conservative recovery, as for any write that failed.
        await controller.retryPendingRevocations()
        XCTAssertFalse(store.hasWriteFailure)
        XCTAssertEqual(try store.load(), [])
    }

    /// The presentation is read again only once the fallback is recorded, under the lease of the failed publication.
    func testAFailedRevocationIsRecordedBeforeItsLeaseEndsAndBeforeTheRefresh() async throws {
        let setup = try ActiveGrant(in: directory)
        let pending = store
        let failing = FailingRevocation(base: setup.coordinator)
        let client = try FakeRepositoryClient(snapshot: AutomationFixtures.snapshot(packages: [setup.package]),
                                              packages: [setup.package])
        let stops = StopLog()
        let controller = AutomationController(
            store: AutomationStore(fileURL: setup.catalogURL), client: client, executor: FakeScriptRunner(),
            installationCoordinator: failing, pendingRevocationStore: pending, hasCaptureConsent: { true },
            stopCapture: {
                stops.entries.append(.init(isUnderLease: pending.isGrantPublicationInProgress,
                                           isBlocked: pending.status(for: setup.revisionID) == .confirmedRevoked))
            },
        )
        await controller.load()

        let revocation = Task { await controller.revokeActivation(id: setup.revisionID) }
        await fulfillment(of: [failing.refreshing], timeout: 5)

        XCTAssertEqual(stops.entries, [.init(isUnderLease: true, isBlocked: true)])
        XCTAssertFalse(pending.isGrantPublicationInProgress)
        XCTAssertNotNil(pending.permitStamp, "the permits are open again")
        XCTAssertEqual(pending.status(for: setup.revisionID), .confirmedRevoked)
        XCTAssertEqual(try granted(setup), [setup.revisionID], "the grant itself still stands")
        XCTAssertEqual(controller.pendingRevocations, [setup.revisionID])

        failing.release()
        let isRevoked = await revocation.value
        XCTAssertFalse(isRevoked)
        XCTAssertEqual(stops.entries.count, 1)
        XCTAssertEqual(try pending.load(), [setup.revisionID])
    }
}

@MainActor
private final class StopLog {
    struct Entry: Equatable {
        let isUnderLease: Bool
        let isBlocked: Bool
    }

    var entries: [Entry] = []
}

/// Fails every deactivation, and then holds the next read of the state until released.
private final class FailingRevocation: InstallationCoordinating, @unchecked Sendable {
    let refreshing = XCTestExpectation(description: "reading the state again")
    private let base: InstallationCoordinator
    private let lock = NSLock()
    private var isArmed = false
    private let resumed = DispatchSemaphore(value: 0)

    init(base: InstallationCoordinator) {
        self.base = base
    }

    func release() {
        resumed.signal()
    }

    func state() throws -> InstallationState {
        let isHeld = lock.withLock {
            defer { isArmed = false }
            return isArmed
        }
        if isHeld {
            refreshing.fulfill()
            // Bounded, so that a failure cannot hang.
            _ = resumed.wait(timeout: .now() + 10)
        }
        return try base.state()
    }

    func deactivate(revisionID _: String, expectedSelectionGeneration _: UUID) throws -> InstallationState {
        lock.withLock { isArmed = true }
        throw AutomationError.saveFailed
    }

    func batch(_ requests: [InstallationRequest], expectedSelectionGeneration: UUID, now: Date) throws -> InstallationState {
        try base.batch(requests, expectedSelectionGeneration: expectedSelectionGeneration, now: now)
    }

    func importLocal(_ bytes: Data, operation: InstallationOperation, expectedSelectionGeneration: UUID) throws -> InstallationState {
        try base.importLocal(bytes, operation: operation, expectedSelectionGeneration: expectedSelectionGeneration)
    }

    func activate(revisionID: String, expectedSelectionGeneration: UUID, approval: InstallationApproval,
                  captureConsent: @Sendable () -> Bool) throws -> InstallationState
    {
        try base.activate(revisionID: revisionID, expectedSelectionGeneration: expectedSelectionGeneration,
                          approval: approval, captureConsent: captureConsent)
    }

    func delete(revisionID: String, expectedSelectionGeneration: UUID) throws -> InstallationState {
        try base.delete(revisionID: revisionID, expectedSelectionGeneration: expectedSelectionGeneration)
    }

    func update(_ request: InstallationRequest, baseRevisionID: String, expectedSelectionGeneration: UUID,
                approval: InstallationApproval?, now: Date, captureConsent: @Sendable () -> Bool) throws -> InstallationState
    {
        try base.update(request, baseRevisionID: baseRevisionID, expectedSelectionGeneration: expectedSelectionGeneration,
                        approval: approval, now: now, captureConsent: captureConsent)
    }
}
