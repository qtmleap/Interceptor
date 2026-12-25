//
//  PendingRevocationStoreTests.swift
//  InterceptorTests
//
//  Persistence of unwritten revocations and what they block.
//

@testable import AutomationCore
import Foundation
@testable import Interceptor
import XCTest

@MainActor
final class PendingRevocationStoreTests: XCTestCase {
    private var directory: URL!

    override func setUp() async throws {
        directory = URL.temporaryDirectory.appending(path: "PendingRevocation-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: directory)
    }

    private var store: PendingRevocationStore {
        PendingRevocationStore(fileURL: directory.appending(path: "nested/pending.json"))
    }

    func testPendingIDsSurviveANewInstanceAndCanBeRemoved() throws {
        XCTAssertEqual(try store.load(), [])
        XCTAssertFalse(store.hasPending)

        try store.insert("plugin|a")
        try store.insert("plugin|b")
        try store.insert("plugin|a")
        XCTAssertEqual(try store.load(), ["plugin|a", "plugin|b"])
        XCTAssertTrue(store.hasPending)
        XCTAssertTrue(store.blocks("plugin|a"))
        XCTAssertFalse(store.blocks("plugin|c"))

        try store.remove("plugin|a")
        try store.remove("plugin|b")
        XCTAssertFalse(store.hasPending)
    }

    func testUnreadableListBlocksEverything() throws {
        try store.insert("plugin|a")
        try Data("{broken".utf8).write(to: XCTUnwrap(store.fileURL))

        XCTAssertThrowsError(try store.load())
        XCTAssertTrue(store.hasPending)
        XCTAssertTrue(store.blocks("never-listed"))
        XCTAssertThrowsError(try store.insert("plugin|b"), "An unreadable list must not be overwritten")
    }

    func testAutoConnectIsRefusedWhileARevocationIsPending() async throws {
        let fixture = try TuberoseFixture(testCase: self)
        let tuberose = fixture.makeTuberose()
        tuberose.activateOnForeground = true
        var attempts = 0
        try fixture.pendingRevocations.insert("plugin|a")

        await tuberose.autoConnect { attempts += 1 }
        XCTAssertEqual(attempts, 0)
        XCTAssertNotNil(tuberose.lastConnectionError)

        try fixture.pendingRevocations.remove("plugin|a")
        await tuberose.autoConnect { attempts += 1 }
        XCTAssertEqual(attempts, 1)
        XCTAssertNil(tuberose.lastConnectionError)
    }

    func testAutoConnectPublishesFailures() async throws {
        let fixture = try TuberoseFixture(testCase: self)
        let tuberose = fixture.makeTuberose()
        tuberose.activateOnForeground = true

        await tuberose.autoConnect { throw CaptureHostList.Failure.noEnabledTargets }

        XCTAssertEqual(tuberose.lastConnectionError, CaptureHostList.Failure.noEnabledTargets.localizedDescription)
        XCTAssertFalse(tuberose.isUpdatingConnection)
    }

    func testFailedRevocationIsPersistedAndReconciledOnNextLaunch() async throws {
        let setup = try ActiveGrant(in: directory)
        let failing = Flag()
        let first = try setup.controller(store: store, failing: failing)
        await first.load()

        failing.isSet = true
        let revoked = await first.revokeActivation(id: setup.revisionID)
        XCTAssertFalse(revoked)
        XCTAssertEqual(try store.load(), [setup.revisionID])

        failing.isSet = false
        let relaunched = try setup.controller(store: store, failing: failing)
        XCTAssertEqual(relaunched.pendingRevocations, [setup.revisionID])
        await relaunched.load()

        XCTAssertTrue(relaunched.pendingRevocations.isEmpty)
        XCTAssertFalse(store.hasPending)
        XCTAssertTrue(try setup.coordinator.state().activation.revisions.isEmpty)
    }

    func testUnreadableListRevokesEveryGrantAndRecovers() async throws {
        let setup = try ActiveGrant(in: directory)
        try FileManager.default.createDirectory(at: directory.appending(path: "nested"), withIntermediateDirectories: true)
        try Data("{broken".utf8).write(to: XCTUnwrap(store.fileURL))
        let controller = try setup.controller(store: store, failing: Flag())

        await controller.load()

        XCTAssertTrue(try setup.coordinator.state().activation.revisions.isEmpty)
        XCTAssertEqual(try store.load(), [])
    }
}

/// One installed and approved plugin in its own directory.
@MainActor
private struct ActiveGrant {
    let catalogURL: URL
    let activationURL: URL
    let coordinator: InstallationCoordinator
    let package: PluginPackage
    let revisionID: String

    init(in directory: URL) throws {
        catalogURL = directory.appending(path: "catalog.json")
        activationURL = directory.appending(path: "active.json")
        coordinator = InstallationCoordinator(catalogURL: catalogURL, activationURL: activationURL)
        package = try PluginPackage.validate(AutomationTemplate.packageBytes(name: "Pending"))
        let empty = try coordinator.state()
        let imported = try coordinator.importLocal(package.bytes, expectedSelectionGeneration: empty.selectionGeneration)
        revisionID = try XCTUnwrap(imported.installed.first).id
        _ = try coordinator.activate(
            revisionID: revisionID, expectedSelectionGeneration: imported.selectionGeneration,
            approval: InstallationApproval(packageBytes: package.bytes, expectedGrantGeneration: imported.activation.generation),
            captureConsent: { true },
        )
    }

    func controller(store pending: PendingRevocationStore, failing: Flag) throws -> AutomationController {
        let writing = InstallationCoordinator(
            catalogURL: catalogURL, activationURL: activationURL,
            catalogWriter: { try $0.replace(with: $1) },
            activationWriter: { file, data in
                if failing.isSet { throw AutomationError.saveFailed }
                try file.replace(with: data)
            },
        )
        let client = try FakeRepositoryClient(snapshot: AutomationFixtures.snapshot(packages: [package]), packages: [package])
        return AutomationController(
            store: AutomationStore(fileURL: catalogURL), client: client, executor: FakeScriptRunner(),
            installationCoordinator: writing, pendingRevocationStore: pending,
            hasCaptureConsent: { true }, stopCapture: {},
        )
    }
}

private final class Flag: @unchecked Sendable {
    private let lock = NSLock()
    private var stored = false
    var isSet: Bool {
        get { lock.withLock { stored } }
        set { lock.withLock { stored = newValue } }
    }
}
