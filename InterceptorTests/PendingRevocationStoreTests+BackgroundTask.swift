//
//  PendingRevocationStoreTests+BackgroundTask.swift
//  InterceptorTests
//
//  A grant change keeps its background time until the lock is released, and does nothing without any.
//

@testable import AutomationCore
import Foundation
@testable import Interceptor
import XCTest

extension PendingRevocationStoreTests {
    private func controller(
        over coordinator: CountingCoordinator, _ setup: ActiveGrant, task: ControlledBackgroundTask,
        stopCapture: @escaping @MainActor () -> Void = {},
    ) throws -> AutomationController {
        let client = try FakeRepositoryClient(snapshot: AutomationFixtures.snapshot(packages: [setup.package]),
                                              packages: [setup.package])
        return AutomationController(
            store: AutomationStore(fileURL: setup.catalogURL), client: client, executor: FakeScriptRunner(),
            installationCoordinator: coordinator, pendingRevocationStore: store, hasCaptureConsent: { true },
            stopCapture: stopCapture, backgroundTasks: task.source,
        )
    }

    func testAnExpirationWaitsForTheLockAndLeavesTheNextReadToTheReturn() async throws {
        let setup = try ActiveGrant(in: directory)
        let coordinator = CountingCoordinator(base: setup.coordinator)
        let task = ControlledBackgroundTask(isHeld: { coordinator.isHolding })
        let controller = try controller(over: coordinator, setup, task: task)
        await controller.load()
        let reads = coordinator.reads
        coordinator.whileHolding = {
            DispatchQueue.main.async { MainActor.assumeIsolated { task.expire() } }
            Thread.sleep(forTimeInterval: 0.3)
        }

        let isRevoked = await controller.revokeActivation(id: setup.revisionID)

        XCTAssertTrue(isRevoked)
        XCTAssertEqual(task.heldWhenEnded, [false], "Ended once, after the lock was released")
        XCTAssertEqual(coordinator.reads, reads + 1, "Only the read ahead of the change")
        XCTAssertTrue(controller.isActive(setup.revisionID), "Not read again yet")

        await controller.retryPendingRevocations()

        XCTAssertEqual(coordinator.reads, reads + 2)
        XCTAssertFalse(controller.isActive(setup.revisionID))
        await controller.retryPendingRevocations()
        XCTAssertEqual(coordinator.reads, reads + 2, "Once")
    }

    func testARefusedBackgroundTaskRefusesTheGrantChangeAndKeepsTheRevocationPending() async throws {
        let setup = try ActiveGrant(in: directory)
        let coordinator = CountingCoordinator(base: setup.coordinator)
        let task = ControlledBackgroundTask()
        let stops = StopLog()
        let controller = try controller(over: coordinator, setup, task: task) {
            stops.entries.append(.init(isUnderLease: false, isBlocked: true))
        }
        await controller.load()
        let reads = coordinator.reads
        let before = try Data(contentsOf: setup.activationURL)
        task.isRefusing = true

        let isRevoked = await controller.revokeActivation(id: setup.revisionID)

        XCTAssertFalse(isRevoked)
        XCTAssertTrue(controller.activationError is CancellationError)
        XCTAssertEqual(coordinator.reads, reads, "No lock is taken")
        XCTAssertEqual(coordinator.writes, 0)
        XCTAssertEqual(try Data(contentsOf: setup.activationURL), before)
        XCTAssertEqual(try store.load(), [setup.revisionID])
        XCTAssertEqual(stops.entries.count, 1)
        XCTAssertEqual(task.heldWhenEnded, [], "Nothing to end")
    }
}

/// Counts what takes the lock, and can stay in a published deactivation as if still holding it.
private final class CountingCoordinator: InstallationCoordinating, @unchecked Sendable {
    private let base: InstallationCoordinator
    private let lock = NSLock()
    private var readCount = 0
    private var writeCount = 0
    private var holding = false
    private var hold: (@Sendable () -> Void)?

    init(base: InstallationCoordinator) {
        self.base = base
    }

    var reads: Int { lock.withLock { readCount } }
    var writes: Int { lock.withLock { writeCount } }
    var isHolding: Bool { lock.withLock { holding } }

    var whileHolding: (@Sendable () -> Void)? {
        get { lock.withLock { hold } }
        set { lock.withLock { hold = newValue } }
    }

    func state() throws -> InstallationState {
        lock.withLock { readCount += 1 }
        return try base.state()
    }

    func deactivate(revisionID: String, expectedSelectionGeneration: UUID) throws -> InstallationState {
        lock.withLock {
            writeCount += 1
            holding = true
        }
        defer { lock.withLock { holding = false } }
        let state = try base.deactivate(revisionID: revisionID, expectedSelectionGeneration: expectedSelectionGeneration)
        whileHolding?()
        return state
    }

    func delete(revisionID: String, expectedSelectionGeneration: UUID) throws -> InstallationState {
        try base.delete(revisionID: revisionID, expectedSelectionGeneration: expectedSelectionGeneration)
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
