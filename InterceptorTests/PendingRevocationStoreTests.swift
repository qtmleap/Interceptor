//
//  PendingRevocationStoreTests.swift
//  InterceptorTests
//
//  Persistence of unwritten revocations and what they block.
//

@testable import AutomationCore
import Foundation
@testable import Interceptor
import Mudmouth
import NetworkExtension
import XCTest

@MainActor
final class PendingRevocationStoreTests: XCTestCase {
    var directory: URL!

    var defaults: UserDefaults!
    private var suite: String!

    override func setUp() async throws {
        suite = "InterceptorTests.\(UUID().uuidString)"
        defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        directory = URL.temporaryDirectory.appending(path: "PendingRevocation-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        try? setWritable(true)
        try? FileManager.default.removeItem(at: directory)
        defaults.removePersistentDomain(forName: suite)
    }

    /// A read-only directory keeps the list readable while every write of it fails.
    func setWritable(_ writable: Bool) throws {
        let nested = directory.appending(path: "nested")
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
        try FileManager.default.setAttributes([.posixPermissions: writable ? 0o700 : 0o500], ofItemAtPath: nested.path)
    }

    var store: PendingRevocationStore {
        PendingRevocationStore(fileURL: directory.appending(path: "nested/pending.json"), defaults: defaults)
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

    /// Runs Auto Connect and applies `change` while it waits for the VPN status.
    private func autoConnectAttempts(
        duringStatusRead change: (Tuberose, TuberoseFixture) throws -> Void,
    ) async throws -> (attempts: Int, tuberose: Tuberose) {
        let fixture = try TuberoseFixture(testCase: self)
        let gate = MainActorGate()
        var source = fixture.vpn.source
        source.current = {
            await gate.wait()
            return .disconnected
        }
        let tuberose = fixture.makeTuberose(vpnSource: source)
        tuberose.activateOnForeground = true
        var attempts = 0
        let connecting = Task { await tuberose.autoConnect { attempts += 1 } }
        await gate.entered()
        // Opened even when the change throws, so the task never outlives the test.
        defer { gate.open() }
        try change(tuberose, fixture)
        gate.open()
        await connecting.value
        return (attempts, tuberose)
    }

    func testAutoConnectStartsWhenNothingChangesWhileTheStatusIsRead() async throws {
        let result = try await autoConnectAttempts { _, _ in }

        XCTAssertEqual(result.attempts, 1)
    }

    func testAutoConnectIsRefusedForARevocationRecordedWhileTheStatusIsRead() async throws {
        let result = try await autoConnectAttempts { _, fixture in
            try fixture.pendingRevocations.insert("plugin|a")
        }

        XCTAssertEqual(result.attempts, 0)
        XCTAssertEqual(result.tuberose.lastConnectionError, String(localized: "AUTO_CONNECT_REVOCATION_PENDING"))
        XCTAssertFalse(result.tuberose.isUpdatingConnection)
    }

    func testAutoConnectIsRefusedForARevocationRecordedAndSettledWhileTheStatusIsRead() async throws {
        let result = try await autoConnectAttempts { _, fixture in
            try fixture.pendingRevocations.insert("plugin|a")
            try fixture.pendingRevocations.remove("plugin|a")
        }

        XCTAssertEqual(result.attempts, 0)
        XCTAssertNil(result.tuberose.lastConnectionError, "Nothing is pending any more")
    }

    func testAutoConnectIsRefusedForAConsentWithdrawnWhileTheStatusIsRead() async throws {
        let result = try await autoConnectAttempts { tuberose, fixture in
            tuberose.revokeCaptureConsent()
            // Granted and switched on again, so only the withdrawal itself can stop the start.
            CaptureAuthorization.grant(in: fixture.consentStore)
            tuberose.activateOnForeground = true
        }

        XCTAssertEqual(result.attempts, 0)
        XCTAssertNil(result.tuberose.lastConnectionError)
    }

    func testFailedWritesBlockEverythingUntilTheFlagIsCleared() throws {
        try store.insert("plugin|a")
        try setWritable(false)

        XCTAssertThrowsError(try store.insert("plugin|b"))
        XCTAssertTrue(store.hasWriteFailure)
        XCTAssertTrue(store.blocks("never-listed"))
        try setWritable(true)
        store.clearWriteFailure()
        XCTAssertFalse(store.blocks("never-listed"))

        try setWritable(false)
        XCTAssertThrowsError(try store.remove("plugin|a"))
        XCTAssertTrue(store.hasPending)
        XCTAssertTrue(store.hasWriteFailure)
    }

    func testAutoConnectIsRefusedAfterAFailedWrite() async throws {
        let fixture = try TuberoseFixture(testCase: self)
        let tuberose = fixture.makeTuberose()
        tuberose.activateOnForeground = true
        var attempts = 0
        let unwritable = URL(filePath: "/dev/null/pending.json")
        let failing = PendingRevocationStore(fileURL: unwritable, defaults: defaults)
        XCTAssertThrowsError(try failing.replace(["plugin|a"]))
        // The flag is shared through the defaults, so another instance with a clean list sees it.
        XCTAssertTrue(store.hasPending)

        let blocked = Tuberose(
            store: SSLProxyingListStore(defaults: fixture.preferences), storage: fixture.storage,
            consentStore: fixture.consentStore, preferences: fixture.preferences, pendingRevocations: store,
            diagnostics: fixture.diagnostics, vpn: fixture.vpn.source, tokenDeletionJournal: fixture.tokenDeletionJournal, observeLifecycle: false,
        )
        await blocked.autoConnect { attempts += 1 }
        XCTAssertEqual(attempts, 0)
        XCTAssertNotNil(blocked.lastConnectionError)

        store.clearWriteFailure()
        await blocked.autoConnect { attempts += 1 }
        XCTAssertEqual(attempts, 1)
    }

    func testUnpersistedRevocationIsSettledWhenTheListCanBeWrittenAgain() async throws {
        let setup = try ActiveGrant(in: directory)
        let failing = SaveFailureSwitch()
        let controller = try setup.controller(store: store, failing: failing)
        await controller.load()

        failing.isSet = true
        try setWritable(false)
        let revoked = await controller.revokeActivation(id: setup.revisionID)
        XCTAssertFalse(revoked)
        XCTAssertTrue(store.hasWriteFailure)

        failing.isSet = false
        await controller.retryPendingRevocations()
        XCTAssertTrue(controller.pendingRevocations.isEmpty, "The grant is revoked even while the list is unwritable")
        XCTAssertTrue(store.hasWriteFailure, "The block stays until the list is written")

        try setWritable(true)
        XCTAssertTrue(controller.needsRevocationReconciliation)
        await controller.retryPendingRevocations()
        XCTAssertFalse(store.hasWriteFailure)
        XCTAssertFalse(store.hasPending)
        XCTAssertFalse(controller.needsRevocationReconciliation)
    }

    /// After a relaunch the unpersisted ID is gone, so the flag alone must revoke every grant.
    func testLeftoverWriteFailureRevokesEveryGrantOnLaunch() async throws {
        let setup = try ActiveGrant(in: directory)
        defaults.set(true, forKey: PendingRevocationStore.writeFailedKey)
        let controller = try setup.controller(store: store, failing: SaveFailureSwitch())

        await controller.load()

        XCTAssertTrue(try setup.coordinator.state().activation.revisions.isEmpty)
        XCTAssertFalse(store.hasWriteFailure)
        XCTAssertEqual(try store.load(), [])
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
        let failing = SaveFailureSwitch()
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
        let controller = try setup.controller(store: store, failing: SaveFailureSwitch())

        await controller.load()

        XCTAssertTrue(try setup.coordinator.state().activation.revisions.isEmpty)
        XCTAssertEqual(try store.load(), [])
    }
}

/// The start itself waits for the VPN configuration, after the last read of the status.
extension PendingRevocationStoreTests {
    /// Runs Auto Connect, applies `change` while the start itself waits, as Mudmouth does for the VPN configuration,
    /// and checks that the tunnel is started only when `isAllowed`.
    private func autoConnect(
        isAllowed: Bool, duringStart change: (Tuberose, TuberoseFixture) throws -> Void,
    ) async throws -> Tuberose {
        let fixture = try TuberoseFixture(testCase: self)
        let gate = MainActorGate()
        var answers: [Bool] = []
        let tuberose = fixture.makeTuberose(connect: { shouldStart in
            await gate.wait()
            // A start that was given no check counts as allowed.
            answers.append(shouldStart?() ?? true)
            if answers.last == true { fixture.vpn.connect() }
        })
        tuberose.activateOnForeground = true
        let connecting = Task { await tuberose.autoConnect() }
        await gate.entered()
        defer { gate.open() }
        try change(tuberose, fixture)
        gate.open()
        await connecting.value
        XCTAssertEqual(answers, [isAllowed])
        XCTAssertEqual(fixture.vpn.connects, isAllowed ? 1 : 0)
        XCTAssertEqual(tuberose.isExpectingCapture, isAllowed)
        XCTAssertFalse(tuberose.isUpdatingConnection)
        return tuberose
    }

    func testAutoConnectStartsWhenNothingChangesDuringTheStart() async throws {
        _ = try await autoConnect(isAllowed: true) { _, _ in }
    }

    func testAutoConnectIsCalledOffForARevocationRecordedDuringTheStart() async throws {
        let tuberose = try await autoConnect(isAllowed: false) { _, fixture in
            try fixture.pendingRevocations.insert("plugin|a")
        }

        XCTAssertEqual(tuberose.lastConnectionError, String(localized: "AUTO_CONNECT_REVOCATION_PENDING"))
    }

    func testAutoConnectIsCalledOffForARevocationRecordedAndSettledDuringTheStart() async throws {
        let tuberose = try await autoConnect(isAllowed: false) { _, fixture in
            try fixture.pendingRevocations.insert("plugin|a")
            try fixture.pendingRevocations.remove("plugin|a")
        }

        XCTAssertNil(tuberose.lastConnectionError, "Nothing is pending any more")
    }

    func testAutoConnectIsCalledOffWhenTurnedOffDuringTheStart() async throws {
        let tuberose = try await autoConnect(isAllowed: false) { tuberose, _ in
            tuberose.activateOnForeground = false
        }

        XCTAssertNil(tuberose.lastConnectionError)
    }
}

/// One installed and approved plugin in its own directory.
@MainActor
struct ActiveGrant {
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

    func controller(store pending: PendingRevocationStore, failing: SaveFailureSwitch,
                    packageCatalog: (any PackageCatalogStoring)? = nil,
                    backgroundTasks: BackgroundTaskSource = .live,
                    stopCapture: @escaping @MainActor () -> Void = {}) throws -> AutomationController
    {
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
            packageCatalog: packageCatalog, automaticPackageBackfill: false,
            installationCoordinator: writing, pendingRevocationStore: pending,
            hasCaptureConsent: { true }, stopCapture: stopCapture, backgroundTasks: backgroundTasks,
        )
    }
}

final class SaveFailureSwitch: @unchecked Sendable {
    private let lock = NSLock()
    private var stored = false
    var isSet: Bool {
        get { lock.withLock { stored } }
        set { lock.withLock { stored = newValue } }
    }
}
