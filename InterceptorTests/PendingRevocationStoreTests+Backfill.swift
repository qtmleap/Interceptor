//
//  PendingRevocationStoreTests+Backfill.swift
//  InterceptorTests
//
//  A read overtaken while the backfill looked at the package database says nothing about what is installed.
//

@testable import AutomationCore
import Foundation
@testable import Interceptor
import os
import XCTest

/// Holds one read of what is incomplete until released. It stores nothing and lacks nothing.
@MainActor
private final class HeldCompletenessCatalog: PackageCatalogStoring {
    let held = XCTestExpectation(description: "reading what is incomplete")
    private let heldRead: Int
    private var reads = 0
    private var waiter: CheckedContinuation<Void, Never>?

    init(heldRead: Int) {
        self.heldRead = heldRead
    }

    func release() {
        waiter?.resume()
        waiter = nil
    }

    func incompleteSnapshots(_: [VerifiedSnapshot]) async throws -> [VerifiedSnapshot] {
        reads += 1
        guard reads == heldRead else { return [] }
        held.fulfill()
        await withCheckedContinuation { waiter = $0 }
        return []
    }

    func synchronize(visible _: [RepositoryRecord], installed _: [InstalledRevision], receipt _: UInt64) async throws {}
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

/// Reads and writes through `base`, until told that the state cannot be read.
private final class UnreadableCoordinator: InstallationCoordinating, @unchecked Sendable {
    private let base: InstallationCoordinator
    private let unreadable = OSAllocatedUnfairLock(initialState: false)

    var isUnreadable: Bool {
        get { unreadable.withLock { $0 } }
        set { unreadable.withLock { $0 = newValue } }
    }

    init(base: InstallationCoordinator) {
        self.base = base
    }

    func state() throws -> InstallationState {
        if isUnreadable { throw AutomationError.corruptStore }
        return try base.state()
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

    func deactivate(revisionID: String, expectedSelectionGeneration: UUID) throws -> InstallationState {
        try base.deactivate(revisionID: revisionID, expectedSelectionGeneration: expectedSelectionGeneration)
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

extension PendingRevocationStoreTests {
    func testARevocationStaysPendingWhenANewerReadFailsWhileTheBackfillReadIsHeld() async throws {
        let setup = try ActiveGrant(in: directory)
        let snapshot = try AutomationFixtures.snapshot(packages: [setup.package])
        // A source with a snapshot, so that every projection asks the package database what it lacks.
        _ = try await AutomationStore(fileURL: setup.catalogURL).accept(snapshot, acknowledgeUnverified: true, now: AutomationFixtures.now)
        try store.insert(setup.revisionID)
        let coordinator = UnreadableCoordinator(base: setup.coordinator)
        // The second projection of the reconciliation: the one that answers for the pending revision.
        let packages = HeldCompletenessCatalog(heldRead: 2)
        let controller = try AutomationController(
            store: AutomationStore(fileURL: setup.catalogURL),
            client: FakeRepositoryClient(snapshot: snapshot, packages: [setup.package]), executor: FakeScriptRunner(),
            packageCatalog: packages, installationCoordinator: coordinator, pendingRevocationStore: store,
            hasCaptureConsent: { true }, stopCapture: {},
        )
        XCTAssertEqual(controller.pendingRevocations, [setup.revisionID])

        let retry = Task { await controller.retryPendingRevocations() }
        await fulfillment(of: [packages.held], timeout: 5)
        coordinator.isUnreadable = true
        let isRead = await controller.refreshCatalog()
        XCTAssertFalse(isRead)
        XCTAssertNil(controller.installationState)
        packages.release()
        await retry.value

        XCTAssertEqual(controller.pendingRevocations, [setup.revisionID])
        XCTAssertEqual(try store.load(), [setup.revisionID])
    }
}
