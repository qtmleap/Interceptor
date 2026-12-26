//
//  PendingRevocationStoreTests+Expiration.swift
//  InterceptorTests
//
//  What a grant change does when its background time runs out.
//

@testable import AutomationCore
import Darwin
import Foundation
@testable import Interceptor
import XCTest

extension PendingRevocationStoreTests {
    func testExpiryEndsAWaitForTheCatalogLockWithoutTakingIt() async throws {
        let setup = try ActiveGrant(in: directory)
        let tasks = BackgroundTaskLog()
        let before = try Data(contentsOf: setup.activationURL)
        var held: Int32 = -1
        let controller = try setup.controller(store: store, failing: SaveFailureSwitch(), backgroundTasks: tasks.source) {
            // Asked once the worker has given up, and before the presentation is read again.
            close(held)
            held = -1
        }
        await controller.load()
        held = open(setup.catalogURL.appendingPathExtension("lock").path, O_RDWR | O_CREAT, 0o600)
        defer { if held >= 0 { close(held) } }
        XCTAssertEqual(flock(held, LOCK_EX | LOCK_NB), 0)

        let revocation = Task { await controller.revokeActivation(id: setup.revisionID) }
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertFalse(tasks.open.isEmpty)
        tasks.expire()
        let isRevoked = await revocation.value

        XCTAssertFalse(isRevoked)
        XCTAssertTrue(controller.activationError is CancellationError, "not the end of the wait by its own limit")
        XCTAssertEqual(held, -1)
        XCTAssertEqual(try Data(contentsOf: setup.activationURL), before)
        XCTAssertEqual(try store.load(), [setup.revisionID])
        XCTAssertTrue(tasks.open.isEmpty)
    }

    func testExpiryWithTheDocumentStagedLeavesTheActivationFileUnchanged() async throws {
        let setup = try ActiveGrant(in: directory)
        let tasks = BackgroundTaskLog()
        let coordinator = InstallationCoordinator(
            catalogURL: setup.catalogURL, activationURL: setup.activationURL,
            catalogWriter: { try $0.replace(with: $1) },
            activationWriter: { file, data in
                try file.replace(with: data) {
                    DispatchQueue.main.sync { MainActor.assumeIsolated { tasks.expire() } }
                }
            },
        )
        let client = try FakeRepositoryClient(snapshot: AutomationFixtures.snapshot(packages: [setup.package]),
                                              packages: [setup.package])
        let controller = AutomationController(
            store: AutomationStore(fileURL: setup.catalogURL), client: client, executor: FakeScriptRunner(),
            installationCoordinator: coordinator, pendingRevocationStore: store, hasCaptureConsent: { true },
            stopCapture: {}, backgroundTasks: tasks.source,
        )
        await controller.load()
        let before = try Data(contentsOf: setup.activationURL)

        let isRevoked = await controller.revokeActivation(id: setup.revisionID)

        XCTAssertFalse(isRevoked)
        XCTAssertTrue(controller.activationError is CancellationError)
        XCTAssertEqual(try Data(contentsOf: setup.activationURL), before)
        XCTAssertEqual(try store.load(), [setup.revisionID])
        XCTAssertFalse(store.isGrantPublicationInProgress)
        XCTAssertTrue(tasks.open.isEmpty)
    }

    func testBackgroundTimeIsGivenBackBeforeTheDisplayDatabaseAndTheRevocationStands() async throws {
        let setup = try ActiveGrant(in: directory)
        let tasks = BackgroundTaskLog()
        let database = HeldPackageCatalog()
        let controller = try setup.controller(store: store, failing: SaveFailureSwitch(), packageCatalog: database,
                                              backgroundTasks: tasks.source)
        await controller.load()
        database.hold()
        defer { database.release() }

        let revocation = Task { await controller.revokeActivation(id: setup.revisionID) }
        await fulfillment(of: [database.held], timeout: 5)
        XCTAssertTrue(tasks.open.isEmpty, "ended ahead of the presentation")
        tasks.expire()
        database.release()
        let isRevoked = await revocation.value

        XCTAssertTrue(isRevoked)
        XCTAssertEqual(try granted(setup), [])
        XCTAssertFalse(store.hasPending)
    }

    func testADeferredCatalogRefreshThatFailsStaysDeferred() async throws {
        let setup = try ActiveGrant(in: directory)
        let controller = try setup.controller(store: store, failing: SaveFailureSwitch())
        await controller.load()
        let catalog = try Data(contentsOf: setup.catalogURL)
        try Data("{broken".utf8).write(to: setup.catalogURL)
        controller.isCatalogRefreshDeferred = true

        await controller.runDeferredCatalogRefresh()

        XCTAssertNotNil(controller.storeError)
        XCTAssertTrue(controller.isCatalogRefreshDeferred)
        try catalog.write(to: setup.catalogURL)
        await controller.runDeferredCatalogRefresh()
        XCTAssertNil(controller.storeError)
        XCTAssertFalse(controller.isCatalogRefreshDeferred)
    }

    func testARefreshDeferredDuringAReadOutlivesThatRead() async throws {
        let setup = try ActiveGrant(in: directory)
        let database = HeldPackageCatalog()
        let controller = try setup.controller(store: store, failing: SaveFailureSwitch(), packageCatalog: database)
        await controller.load()
        controller.isCatalogRefreshDeferred = true
        database.hold()
        defer { database.release() }
        let read = Task { await controller.refreshActivation() }
        await fulfillment(of: [database.held], timeout: 5)
        let expired = GrantExpiration()
        expired.expire()

        await controller.refreshCatalog(after: expired)
        database.release()
        await read.value

        XCTAssertTrue(controller.isCatalogRefreshDeferred)
        await controller.refreshActivation()
        XCTAssertFalse(controller.isCatalogRefreshDeferred, "Read since it was put off")
    }

    /// Background time may be refused or already over when it is asked for.
    func testExpiryBeforeTheWorkerStartsCancelsItAtOnce() async throws {
        let expiration = GrantExpiration()
        expiration.expire()

        XCTAssertThrowsError(try expiration.check()) { XCTAssertTrue($0 is CancellationError) }
        do {
            try await expiration.run { try Task.checkCancellation() }
        } catch { XCTAssertTrue(error is CancellationError) }
        let cancelled = SaveFailureSwitch()
        expiration.onExpiration { cancelled.isSet = true }
        XCTAssertTrue(cancelled.isSet)
    }
}
