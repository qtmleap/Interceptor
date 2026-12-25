//
//  SharedStorageRecoveryTests.swift
//  InterceptorTests
//
//  A shared container that is missing at launch is picked up once it can be reached, without a relaunch.
//

import AutomationCore
import Foundation
@testable import Interceptor
import os
import XCTest

/// Stands in for the lookup of the shared container, which answers `nil` until it can be reached.
private final class Lookup: Sendable {
    private let stored = OSAllocatedUnfairLock<URL?>(initialState: nil)

    var url: URL? {
        get { stored.withLock { $0 } }
        set { stored.withLock { $0 = newValue } }
    }
}

@MainActor
final class SharedStorageRecoveryTests: XCTestCase {
    private var directory: URL!
    private var catalogURL: URL!
    private var activationURL: URL!
    private var pendingURL: URL!
    private var suite: String!
    private var defaults: UserDefaults!
    private let container = Lookup()

    override func setUpWithError() throws {
        directory = URL.temporaryDirectory.appending(path: "Recovery-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        catalogURL = directory.appending(path: "catalog.json")
        activationURL = directory.appending(path: "active.json")
        pendingURL = directory.appending(path: "pending-revocations.json")
        suite = "InterceptorTests.\(UUID().uuidString)"
        defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    }

    override func tearDownWithError() throws {
        defaults.removePersistentDomain(forName: suite)
        try FileManager.default.removeItem(at: directory)
    }

    /// Built as `AutomationController.live()` builds it, over `container` instead of the App Group.
    private func controller() throws -> AutomationController {
        let (container, catalogURL, pendingURL) = (container, catalogURL!, pendingURL!)
        let package = try AutomationFixtures.package(name: "Remote")
        let client = try FakeRepositoryClient(snapshot: AutomationFixtures.snapshot(packages: [package]), packages: [package])
        return AutomationController(
            store: AutomationStore(fileURL: catalogURL), client: client, executor: FakeScriptRunner(),
            installationCoordinator: InstallationCoordinator(catalogURL: catalogURL, activationURL: nil),
            installationAvailable: false,
            pendingRevocationStore: PendingRevocationStore(
                resolvingFileURL: { container.url == nil ? nil : pendingURL }, defaults: defaults,
            ),
            sharedStorage: { container.url.map { SharedAutomationStorage(catalogURL: catalogURL, activationURL: $0) } },
            hasCaptureConsent: { true }, stopCapture: {},
        )
    }

    /// An enabled plugin left by an earlier run.
    private func activatePlugin() throws -> String {
        let coordinator = InstallationCoordinator(catalogURL: catalogURL, activationURL: activationURL)
        let bytes = try AutomationTemplate.packageBytes(name: "Enabled")
        let imported = try coordinator.importLocal(bytes, expectedSelectionGeneration: coordinator.state().selectionGeneration)
        let revision = try XCTUnwrap(imported.installed.first)
        _ = try coordinator.activate(
            revisionID: revision.id, expectedSelectionGeneration: imported.selectionGeneration,
            approval: InstallationApproval(packageBytes: bytes, expectedGrantGeneration: imported.activation.generation),
            captureConsent: { true },
        )
        return revision.id
    }

    func testPluginsCanBeInstalledAndEnabledOnceTheContainerIsReachable() async throws {
        let controller = try controller()
        await controller.start()
        let early = await controller.createExample(name: "Too early")
        XCTAssertNil(early)
        XCTAssertEqual(controller.actionError as? InstallationError, .activationUnavailable)
        await controller.refreshSharedStorageAvailability()
        XCTAssertNil(controller.activationStore)

        container.url = activationURL
        await controller.refreshSharedStorageAvailability()

        XCTAssertNotNil(controller.activationStore)
        let created = await controller.createExample(name: "Recovered")
        let revision = try XCTUnwrap(created)
        let generation = try XCTUnwrap(controller.activationSnapshot).generation
        await controller.activate(revision, expectedGeneration: generation)
        XCTAssertNil(controller.activationError)
        XCTAssertTrue(controller.isActive(revision.id))
    }

    func testAContainerReachableBeforeTheFirstLoadNeedsNoRefresh() async throws {
        let id = try activatePlugin()
        let controller = try controller()
        container.url = activationURL

        await controller.start()

        XCTAssertTrue(controller.isActive(id))
    }

    func testARevocationOnDiskIsAppliedOnceTheContainerIsReachable() async throws {
        let id = try activatePlugin()
        try PendingRevocationStore(fileURL: pendingURL, defaults: defaults).insert(id)
        let controller = try controller()
        await controller.start()
        XCTAssertFalse(controller.needsRevocationReconciliation)

        container.url = activationURL
        await controller.refreshSharedStorageAvailability()

        XCTAssertEqual(controller.scripts.map(\.id), [id])
        XCTAssertFalse(controller.isActive(id))
        XCTAssertTrue(controller.pendingRevocations.isEmpty)
        XCTAssertFalse(controller.needsRevocationReconciliation)
    }

    func testUnknownRevocationsAreNotSettledWithoutTheContainer() async throws {
        let id = try activatePlugin()
        defaults.set(true, forKey: PendingRevocationStore.writeFailedKey)
        let controller = try controller()

        await controller.start()
        await controller.retryPendingRevocations()

        XCTAssertTrue(controller.needsRevocationReconciliation)
        XCTAssertTrue(defaults.bool(forKey: PendingRevocationStore.writeFailedKey))

        container.url = activationURL
        await controller.refreshSharedStorageAvailability()

        XCTAssertFalse(controller.isActive(id), "Which revocations were lost is unknown, so every grant goes")
        XCTAssertFalse(controller.needsRevocationReconciliation)
        XCTAssertFalse(defaults.bool(forKey: PendingRevocationStore.writeFailedKey))
    }

    func testARevocationStoreFindsTheContainerWhenItAppears() throws {
        let (container, pendingURL) = try (container, XCTUnwrap(pendingURL))
        let store = PendingRevocationStore(resolvingFileURL: { container.url == nil ? nil : pendingURL }, defaults: defaults)
        try PendingRevocationStore(fileURL: pendingURL, defaults: defaults).insert("on disk")
        XCTAssertFalse(store.blocks("on disk"))

        container.url = activationURL

        XCTAssertTrue(store.blocks("on disk"))
        try store.insert("added")
        XCTAssertEqual(try store.load(), ["on disk", "added"])
    }

    func testDiagnosticsAreKeptAndErasedOnceTheContainerIsReachable() async throws {
        let (container, fileURL) = (container, directory.appending(path: "plugin-diagnostics.json"))
        let store = PluginExecutionDiagnosticsStore(sharedFileURL: { container.url == nil ? nil : fileURL }, flushDelay: 60)
        let subject = PluginDiagnosticSubject(host: "a.example.com", pluginID: nil)
        store.record(subject, .executed)
        XCTAssertNil(store.lockURL)
        await assertThrowsErrorAsync { try await store.clearAsync() } verify: {
            XCTAssertEqual($0 as? PluginExecutionDiagnosticsError, .storageUnavailable)
        }

        container.url = activationURL
        XCTAssertTrue(store.entries().isEmpty, "What was recorded without the container is dropped")
        store.record(subject, .failed)
        XCTAssertEqual(store.entries().map(\.lastOutcome), [.failed])
        XCTAssertTrue(FileManager.default.fileExists(atPath: fileURL.path))

        try await store.clearAsync()
        XCTAssertTrue(store.entries().isEmpty)
    }
}
