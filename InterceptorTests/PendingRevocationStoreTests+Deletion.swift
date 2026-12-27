//
//  PendingRevocationStoreTests+Deletion.swift
//  InterceptorTests
//
//  A deletion that fails leaves the revision revoked, whatever its grant read as when it began.
//

@testable import AutomationCore
import Foundation
@testable import Interceptor
import XCTest

extension PendingRevocationStoreTests {
    func testAPluginEnabledWhileItsFailingDeletionWaitsIsLeftRevokedAndStopsCapture() async throws {
        let setup = try ActiveGrant(in: directory)
        let disabled = try setup.coordinator.state()
        _ = try setup.coordinator.deactivate(revisionID: setup.revisionID, expectedSelectionGeneration: disabled.selectionGeneration)
        let coordinator = EnabledThenFailedDeletion(base: setup.coordinator, setup: setup, store: store)
        let client = try FakeRepositoryClient(snapshot: AutomationFixtures.snapshot(packages: [setup.package]),
                                              packages: [setup.package])
        let stops = StopLog()
        let controller = AutomationController(
            store: AutomationStore(fileURL: setup.catalogURL), client: client, executor: FakeScriptRunner(),
            installationCoordinator: coordinator, pendingRevocationStore: store, hasCaptureConsent: { true },
            stopCapture: { stops.entries.append(.init(isUnderLease: false, isBlocked: true)) },
        )
        await controller.load()
        XCTAssertFalse(controller.isActive(setup.revisionID))
        XCTAssertFalse(store.hasPending)

        await controller.deleteScript(id: setup.revisionID)

        XCTAssertEqual(controller.actionError as? AutomationError, .saveFailed)
        XCTAssertEqual(coordinator.listedBeforeDeleting, .confirmedRevoked)
        XCTAssertEqual(try granted(setup), [setup.revisionID], "enabled by the other window")
        XCTAssertEqual(store.status(for: setup.revisionID), .confirmedRevoked)
        XCTAssertEqual(controller.pendingRevocations, [setup.revisionID])
        XCTAssertEqual(stops.entries.count, 1)

        await controller.retryPendingRevocations()

        XCTAssertEqual(try granted(setup), [])
        XCTAssertTrue(controller.pendingRevocations.isEmpty)
        XCTAssertFalse(store.hasPending)
    }

    func testAnEarlierRevocationCompletingLateKeepsThePendingEntryOfAFailedDeletion() async throws {
        let setup = try ActiveGrant(in: directory)
        let coordinator = HeldRevocationReceipt(base: setup.coordinator)
        defer { coordinator.release() }
        let client = try FakeRepositoryClient(snapshot: AutomationFixtures.snapshot(packages: [setup.package]),
                                              packages: [setup.package])
        let controller = AutomationController(
            store: AutomationStore(fileURL: setup.catalogURL), client: client, executor: FakeScriptRunner(),
            installationCoordinator: coordinator, pendingRevocationStore: store, hasCaptureConsent: { true },
        )
        await controller.load()
        let revocation = Task { await controller.revokeActivation(id: setup.revisionID) }
        await fulfillment(of: [coordinator.published], timeout: 5)

        await controller.deleteScript(id: setup.revisionID)

        XCTAssertEqual(controller.pendingRevocations, [setup.revisionID])
        XCTAssertEqual(try store.load(), [setup.revisionID])

        coordinator.release()
        let isRevoked = await revocation.value

        XCTAssertTrue(isRevoked)
        XCTAssertEqual(controller.pendingRevocations, [setup.revisionID])
        XCTAssertEqual(try store.load(), [setup.revisionID])
        XCTAssertEqual(store.status(for: setup.revisionID), .confirmedRevoked)
    }

    /// A list write that fails leaves a flag, and settling it must not put back what a later deletion has fulfilled.
    func testARevocationSupersededByADeletionIsNotListedAgainOnceTheListCanBeWritten() async throws {
        let setup = try ActiveGrant(in: directory)
        let coordinator = HeldRevocationReceipt(base: setup.coordinator, isFailingDeletion: false)
        defer { coordinator.release() }
        let client = try FakeRepositoryClient(snapshot: AutomationFixtures.snapshot(packages: [setup.package]),
                                              packages: [setup.package])
        let controller = AutomationController(
            store: AutomationStore(fileURL: setup.catalogURL), client: client, executor: FakeScriptRunner(),
            installationCoordinator: coordinator, pendingRevocationStore: store, hasCaptureConsent: { true },
        )
        await controller.load()
        try setWritable(false)
        let revocation = Task { await controller.revokeActivation(id: setup.revisionID) }
        await fulfillment(of: [coordinator.published], timeout: 5)
        XCTAssertTrue(store.hasWriteFailure)
        try setWritable(true)

        await controller.deleteScript(id: setup.revisionID)
        coordinator.release()
        let isRevoked = await revocation.value

        XCTAssertTrue(isRevoked)
        XCTAssertTrue(controller.scripts.isEmpty)
        XCTAssertEqual(try store.load(), [])
        XCTAssertFalse(store.hasPending)
        XCTAssertTrue(controller.pendingRevocations.isEmpty)
        XCTAssertFalse(controller.needsRevocationReconciliation)
    }

    /// Reconciling a deletion that failed for a plugin nobody enabled must not leave it listed for good.
    func testAFailedDeletionOfADisabledPluginIsSettledByTheNextRetry() async throws {
        let setup = try ActiveGrant(in: directory)
        let failing = SaveFailureSwitch()
        let controller = try setup.controller(store: store, failing: failing)
        await controller.load()
        let isRevoked = await controller.revokeActivation(id: setup.revisionID)
        XCTAssertTrue(isRevoked)
        failing.isSet = true

        await controller.deleteScript(id: setup.revisionID)

        XCTAssertEqual(store.status(for: setup.revisionID), .confirmedRevoked)
        failing.isSet = false
        await controller.retryPendingRevocations()
        XCTAssertTrue(controller.pendingRevocations.isEmpty)
        XCTAssertFalse(store.hasPending)
        XCTAssertEqual(controller.scripts.map(\.id), [setup.revisionID], "still installed")
    }
}

/// The revocation is published, but its receipt is held until released. Every deletion fails, unless told otherwise.
private final class HeldRevocationReceipt: InstallationCoordinating, @unchecked Sendable {
    let published = XCTestExpectation(description: "revocation published")
    private let base: InstallationCoordinator
    private let resumed = DispatchSemaphore(value: 0)
    private let isFailingDeletion: Bool

    init(base: InstallationCoordinator, isFailingDeletion: Bool = true) {
        self.base = base
        self.isFailingDeletion = isFailingDeletion
    }

    func release() {
        resumed.signal()
    }

    func deactivate(revisionID: String, expectedSelectionGeneration: UUID) throws -> InstallationState {
        let receipt = try base.deactivate(revisionID: revisionID, expectedSelectionGeneration: expectedSelectionGeneration)
        published.fulfill()
        // Bounded, so that a failure cannot hang.
        _ = resumed.wait(timeout: .now() + 10)
        return receipt
    }

    func delete(revisionID: String, expectedSelectionGeneration: UUID) throws -> InstallationState {
        if isFailingDeletion { throw AutomationError.saveFailed }
        return try base.delete(revisionID: revisionID, expectedSelectionGeneration: expectedSelectionGeneration)
    }

    func state() throws -> InstallationState {
        try base.state()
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

    func update(_ request: InstallationRequest, baseRevisionID: String, expectedSelectionGeneration: UUID,
                approval: InstallationApproval?, now: Date, captureConsent: @Sendable () -> Bool) throws -> InstallationState
    {
        try base.update(request, baseRevisionID: baseRevisionID, expectedSelectionGeneration: expectedSelectionGeneration,
                        approval: approval, now: now, captureConsent: captureConsent)
    }
}

/// Another window enables the revision ahead of its deletion, which then fails.
private final class EnabledThenFailedDeletion: InstallationCoordinating, @unchecked Sendable {
    private let base: InstallationCoordinator
    private let package: PluginPackage
    private let store: PendingRevocationStore
    private let lock = NSLock()
    private var status: PendingRevocationStatus?

    init(base: InstallationCoordinator, setup: ActiveGrant, store: PendingRevocationStore) {
        self.base = base
        package = setup.package
        self.store = store
    }

    /// What the pending list said once the deletion had begun.
    var listedBeforeDeleting: PendingRevocationStatus? {
        lock.withLock { status }
    }

    func delete(revisionID: String, expectedSelectionGeneration: UUID) throws -> InstallationState {
        lock.withLock { status = store.status(for: revisionID) }
        let before = try base.state()
        _ = try base.activate(
            revisionID: revisionID, expectedSelectionGeneration: expectedSelectionGeneration,
            approval: InstallationApproval(packageBytes: package.bytes, expectedGrantGeneration: before.activation.generation),
            captureConsent: { true },
        )
        throw AutomationError.saveFailed
    }

    func state() throws -> InstallationState {
        try base.state()
    }

    func deactivate(revisionID: String, expectedSelectionGeneration: UUID) throws -> InstallationState {
        try base.deactivate(revisionID: revisionID, expectedSelectionGeneration: expectedSelectionGeneration)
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

    func update(_ request: InstallationRequest, baseRevisionID: String, expectedSelectionGeneration: UUID,
                approval: InstallationApproval?, now: Date, captureConsent: @Sendable () -> Bool) throws -> InstallationState
    {
        try base.update(request, baseRevisionID: baseRevisionID, expectedSelectionGeneration: expectedSelectionGeneration,
                        approval: approval, now: now, captureConsent: captureConsent)
    }
}
