//
//  PendingRevocationStoreTests+Recovery.swift
//  InterceptorTests
//
//  What the controller records when a revocation fails, and when it takes the list for lost.
//

@testable import AutomationCore
import Foundation
@testable import Interceptor
import UIKit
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
}

/// The background tasks begun and not ended.
@MainActor
private final class BackgroundTaskLog {
    private(set) var open = Set<Int>()
    private var last = 0

    var source: BackgroundTaskSource {
        BackgroundTaskSource(
            begin: { [self] _, _ in
                last += 1
                open.insert(last)
                return UIBackgroundTaskIdentifier(rawValue: last)
            },
            end: { [self] in open.remove($0.rawValue) },
        )
    }
}

/// Holds the first synchronization after `hold` until released. It stores nothing.
@MainActor
private final class HeldPackageCatalog: PackageCatalogStoring {
    let held = XCTestExpectation(description: "synchronizing the catalog")
    private var isHolding = false
    private var waiter: CheckedContinuation<Void, Never>?

    func hold() {
        isHolding = true
    }

    func release() {
        isHolding = false
        waiter?.resume()
        waiter = nil
    }

    func synchronize(visible _: [RepositoryRecord], installed _: [InstalledRevision], receipt _: UInt64) async throws {
        guard isHolding else { return }
        isHolding = false
        held.fulfill()
        await withCheckedContinuation { waiter = $0 }
    }

    func stage(_: VerifiedSnapshot, packages _: [PluginPackage], leaseID _: UUID) async throws {}
    func finish(leaseID _: UUID, visible _: [RepositoryRecord]) async throws {}
    func rows(visible _: [RepositoryRecord], installed _: [InstalledRevision], query _: String, source _: String?,
              category _: PackageCatalogCategoryFilter) throws -> [PackageCatalogRow] { [] }
    func categories(in _: RepositoryRecord) throws -> [PackageCatalogCategory] { [] }
    func detail(in _: RepositoryRecord, entryID _: UUID) throws -> PluginPackagePresentation? { nil }
    func packageBytes(in _: RepositoryRecord, entry _: IndexEntry) throws -> Data? { nil }
    func reusableBytes(sha256 _: String) throws -> Data? { nil }
    func isComplete(_: VerifiedSnapshot) throws -> Bool { true }
}

@MainActor
private final class StopLog {
    struct Entry: Equatable {
        let isUnderLease: Bool
        let isBlocked: Bool
    }

    var entries: [Entry] = []
}

/// Fails every deactivation, and then holds the next read of the state until released. Or, when holding the
/// deactivation, holds that until released and then carries it out.
private final class InterruptedRevocation: InstallationCoordinating, @unchecked Sendable {
    let refreshing = XCTestExpectation(description: "reading the state again")
    let deactivating = XCTestExpectation(description: "deactivating")
    private let isHoldingDeactivation: Bool
    private let base: InstallationCoordinator
    private let lock = NSLock()
    private var isArmed = false
    private let resumed = DispatchSemaphore(value: 0)

    init(base: InstallationCoordinator, isHoldingDeactivation: Bool = false) {
        self.base = base
        self.isHoldingDeactivation = isHoldingDeactivation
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

    func deactivate(revisionID: String, expectedSelectionGeneration: UUID) throws -> InstallationState {
        if isHoldingDeactivation {
            deactivating.fulfill()
            _ = resumed.wait(timeout: .now() + 10)
            return try base.deactivate(revisionID: revisionID, expectedSelectionGeneration: expectedSelectionGeneration)
        }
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
