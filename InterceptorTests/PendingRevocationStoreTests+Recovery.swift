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

    func granted(_ setup: ActiveGrant) throws -> [String] {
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
        let failing = InterruptedRevocation(base: setup.coordinator)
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

    /// The intent is listed and the grant revoked while the display database still holds up the presentation.
    func testARevocationDoesNotWaitForTheDisplayDatabase() async throws {
        let setup = try ActiveGrant(in: directory)
        let database = HeldPackageCatalog()
        let controller = try setup.controller(store: store, failing: SaveFailureSwitch(), packageCatalog: database)
        await controller.load()
        database.hold()
        defer { database.release() }

        let revocation = Task { await controller.revokeActivation(id: setup.revisionID) }
        await fulfillment(of: [database.held], timeout: 5)

        XCTAssertEqual(store.status(for: setup.revisionID), .confirmedRevoked)
        XCTAssertEqual(try granted(setup), [], "revoked before the database has caught up")

        database.release()
        let isRevoked = await revocation.value
        XCTAssertTrue(isRevoked)
        XCTAssertFalse(store.hasPending)
    }

    /// Quit while the write is under way: only the list tells the next launch.
    func testARevocationCutShortIsCarriedOutByTheNextController() async throws {
        let setup = try ActiveGrant(in: directory)
        let held = InterruptedRevocation(base: setup.coordinator, isHoldingDeactivation: true)
        let client = try FakeRepositoryClient(snapshot: AutomationFixtures.snapshot(packages: [setup.package]),
                                              packages: [setup.package])
        let tasks = BackgroundTaskLog()
        let first = AutomationController(
            store: AutomationStore(fileURL: setup.catalogURL), client: client, executor: FakeScriptRunner(),
            installationCoordinator: held, pendingRevocationStore: store, hasCaptureConsent: { true }, stopCapture: {},
            backgroundTasks: tasks.source,
        )
        await first.load()
        let revocation = Task { await first.revokeActivation(id: setup.revisionID) }
        defer { held.release() }
        await fulfillment(of: [held.deactivating], timeout: 5)
        XCTAssertEqual(try store.load(), [setup.revisionID])
        XCTAssertEqual(try granted(setup), [setup.revisionID])
        XCTAssertFalse(tasks.open.isEmpty, "background time is held while the grants are written")

        let relaunched = try setup.controller(store: store, failing: SaveFailureSwitch())
        XCTAssertEqual(relaunched.pendingRevocations, [setup.revisionID])
        await relaunched.load()

        XCTAssertEqual(try granted(setup), [])
        XCTAssertTrue(relaunched.pendingRevocations.isEmpty)
        XCTAssertFalse(store.hasPending)

        held.release()
        _ = await revocation.value
        XCTAssertTrue(tasks.open.isEmpty, "every background task is ended")
    }

    func testAFailedDeletionOfAnEnabledPluginLeavesItRevokedAndStopsCapture() async throws {
        let setup = try ActiveGrant(in: directory)
        let failing = SaveFailureSwitch()
        let stops = StopLog()
        let tasks = BackgroundTaskLog()
        let controller = try setup.controller(store: store, failing: failing, backgroundTasks: tasks.source) {
            stops.entries.append(.init(isUnderLease: false, isBlocked: true))
        }
        await controller.load()
        failing.isSet = true

        await controller.deleteScript(id: setup.revisionID)

        XCTAssertEqual(controller.actionError as? AutomationError, .saveFailed)
        XCTAssertEqual(try granted(setup), [setup.revisionID], "the grant itself still stands")
        XCTAssertEqual(store.status(for: setup.revisionID), .confirmedRevoked)
        XCTAssertEqual(controller.pendingRevocations, [setup.revisionID])
        XCTAssertEqual(stops.entries.count, 1)
        XCTAssertTrue(tasks.open.isEmpty)

        await controller.deleteScript(id: setup.revisionID)
        XCTAssertEqual(stops.entries.count, 1, "one stop for one pending revocation")

        failing.isSet = false
        await controller.retryPendingRevocations()
        XCTAssertEqual(try granted(setup), [])
        XCTAssertFalse(store.hasPending)
    }

    func testADeletionDoesNotWaitForTheDisplayDatabase() async throws {
        let setup = try ActiveGrant(in: directory)
        let database = HeldPackageCatalog()
        let controller = try setup.controller(store: store, failing: SaveFailureSwitch(), packageCatalog: database)
        await controller.load()
        database.hold()
        defer { database.release() }

        let deletion = Task { await controller.deleteScript(id: setup.revisionID) }
        await fulfillment(of: [database.held], timeout: 5)

        XCTAssertEqual(store.status(for: setup.revisionID), .confirmedRevoked)
        XCTAssertEqual(try granted(setup), [], "deleted before the database has caught up")

        database.release()
        await deletion.value
        XCTAssertNil(controller.actionError)
        XCTAssertTrue(controller.scripts.isEmpty)
        XCTAssertFalse(store.hasPending)
    }

    /// Quit before the deletion is written: the next launch finds it listed and takes the grant away.
    func testADeletionCutShortIsRevokedByTheNextController() async throws {
        let setup = try ActiveGrant(in: directory)
        let held = InterruptedRevocation(base: setup.coordinator, isHoldingDeletion: true)
        let client = try FakeRepositoryClient(snapshot: AutomationFixtures.snapshot(packages: [setup.package]),
                                              packages: [setup.package])
        let tasks = BackgroundTaskLog()
        let first = AutomationController(
            store: AutomationStore(fileURL: setup.catalogURL), client: client, executor: FakeScriptRunner(),
            installationCoordinator: held, pendingRevocationStore: store, hasCaptureConsent: { true }, stopCapture: {},
            backgroundTasks: tasks.source,
        )
        await first.load()
        let deletion = Task { await first.deleteScript(id: setup.revisionID) }
        defer { held.release() }
        await fulfillment(of: [held.deleting], timeout: 5)
        XCTAssertEqual(try store.load(), [setup.revisionID])
        XCTAssertEqual(try granted(setup), [setup.revisionID])
        XCTAssertFalse(tasks.open.isEmpty, "background time is held while the deletion is written")

        let relaunched = try setup.controller(store: store, failing: SaveFailureSwitch())
        XCTAssertEqual(relaunched.pendingRevocations, [setup.revisionID])
        await relaunched.load()

        XCTAssertEqual(try granted(setup), [])
        XCTAssertFalse(relaunched.isActive(setup.revisionID))
        XCTAssertFalse(store.hasPending)

        held.release()
        await deletion.value
        XCTAssertTrue(tasks.open.isEmpty, "every background task is ended")
    }
}
