//
//  AutomationCancellationTests.swift
//  InterceptorTests
//
//  Withdrawing consent ends the Refresh and the backfill, and a run that was ended leaves the next one alone.
//

import AutomationCore
import AutomationRepository
import Foundation
@testable import Interceptor
import XCTest

@MainActor
final class AutomationCancellationTests: XCTestCase {
    private var directory: URL!

    override func setUp() {
        directory = URL.temporaryDirectory.appending(path: "Cancellation-\(UUID().uuidString)")
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: directory)
    }

    func testWithdrawingConsentEndsARefreshBeforeTheNextSource() async throws {
        try await assertRefreshEnds(cancelling: true)
    }

    /// Consent is asked again after every suspension, also when nothing cancels the run.
    func testARefreshStopsOnceConsentIsGoneEvenUncancelled() async throws {
        try await assertRefreshEnds(cancelling: false)
    }

    private func assertRefreshEnds(cancelling: Bool) async throws {
        let sources = try ["a", "b", "c"].map { try source($0, packages: []) }
        let client = HeldRepositoryClient(snapshots: sources)
        let consent = SwitchableConsent()
        let controller = try await makeController(client, sources: sources, consent: consent)
        let browser = PluginBrowserModel(controller: controller)
        client.holdPreviews = true
        let refresh = Task { await browser.refreshSources() }
        let started = await waitUntil { client.previewed.count == 1 }
        XCTAssertTrue(started)
        XCTAssertTrue(browser.isRefreshing)
        let before = controller.catalog

        consent.isGranted = false
        if cancelling {
            controller.cancelStartup()
            XCTAssertFalse(browser.isRefreshing)
        }
        client.releaseAll()
        await refresh.value

        XCTAssertEqual(client.previewed, [sources[0].url])
        XCTAssertEqual(controller.catalog, before)
        XCTAssertTrue(browser.refreshErrors.isEmpty)
        XCTAssertNil(controller.actionError)
        XCTAssertFalse(browser.isRefreshing)
    }

    /// The run that was ended finishes late, and must not take the next one's place.
    func testARefreshEndedByWithdrawalLeavesTheNextOneRunning() async throws {
        let sources = try [source("a", packages: [])]
        let client = HeldRepositoryClient(snapshots: sources)
        let controller = try await makeController(client, sources: sources)
        let browser = PluginBrowserModel(controller: controller)
        client.holdPreviews = true
        let first = Task { await browser.refreshSources() }
        let firstStarted = await waitUntil { client.previewed.count == 1 }
        XCTAssertTrue(firstStarted)
        controller.cancelStartup()
        let second = Task { await browser.refreshSources() }
        let secondStarted = await waitUntil { client.previewed.count == 2 }
        XCTAssertTrue(secondStarted)

        client.releaseFirst()
        await first.value

        XCTAssertTrue(browser.isRefreshing)
        XCTAssertTrue(browser.refreshErrors.isEmpty)
        let joined = Task { await browser.refreshSources() }
        client.releaseAll()
        await second.value
        await joined.value
        XCTAssertEqual(client.previewed.count, 2, "A later call joins the run under way")
        XCTAssertFalse(browser.isRefreshing)
    }

    func testACancelledBackfillLeavesItsReplacementAlone() async throws {
        let a = try AutomationFixtures.package(name: "First source")
        let b = try AutomationFixtures.package(name: "Second source")
        let sources = try [source("a", packages: [a]), source("b", packages: [b])]
        let client = HeldRepositoryClient(snapshots: sources, packages: [a, b])
        let consent = SwitchableConsent()
        let database = try PackageCatalogDatabase(url: directory.appending(path: "PackageCatalog"))
        client.holdPackages = true
        let controller = try await makeController(client, sources: sources, consent: consent, packageCatalog: database)
        let firstStarted = await waitUntil { client.fetched == [a.manifest.id] }
        XCTAssertTrue(firstStarted)
        let first = try XCTUnwrap(controller.packageBackfillTask)

        consent.isGranted = false
        controller.cancelStartup()
        XCTAssertTrue(first.isCancelled)
        XCTAssertFalse(controller.isBackfillingPackages)
        consent.isGranted = true
        await controller.refreshCatalog()
        let second = try XCTUnwrap(controller.packageBackfillTask)
        client.releaseFirst()
        await first.value
        let secondStarted = await waitUntil { client.fetched == [a.manifest.id, b.manifest.id] }
        XCTAssertTrue(secondStarted)

        XCTAssertEqual(controller.packageBackfillTask, second)
        XCTAssertTrue(controller.isBackfillingPackages)
        consent.isGranted = false
        controller.cancelStartup()
        XCTAssertTrue(second.isCancelled)
        XCTAssertNil(controller.packageBackfillTask)
        XCTAssertFalse(controller.isBackfillingPackages)
        client.releaseAll()
        await second.value
        XCTAssertFalse(try database.isComplete(sources[1]))
    }

    func testABackfillCancelledByWithdrawalIsRetriedOnceConsentReturns() async throws {
        try await assertWithdrawnBackfillIsRetried(consentReturnsFirst: false)
    }

    /// Consent can return while the cancelled download is still ending, when its snapshot still counts as attempted.
    func testAWithdrawnBackfillStillEndingDoesNotStrandItsSnapshot() async throws {
        try await assertWithdrawnBackfillIsRetried(consentReturnsFirst: true)
    }

    private func assertWithdrawnBackfillIsRetried(consentReturnsFirst: Bool) async throws {
        let package = try AutomationFixtures.package(name: "Interrupted")
        let sources = try [source("a", packages: [package])]
        let client = HeldRepositoryClient(snapshots: sources, packages: [package])
        let consent = SwitchableConsent()
        let database = try PackageCatalogDatabase(url: directory.appending(path: "PackageCatalog"))
        client.holdPackages = true
        let controller = try await makeController(client, sources: sources, consent: consent, packageCatalog: database)
        let started = await waitUntil { client.fetched == [package.manifest.id] }
        XCTAssertTrue(started)
        let first = try XCTUnwrap(controller.packageBackfillTask)

        consent.isGranted = false
        controller.cancelStartup()
        if consentReturnsFirst {
            consent.isGranted = true
            await controller.start()
            client.releaseAll()
            await first.value
        } else {
            client.releaseAll()
            await first.value
            XCTAssertNil(controller.packageBackfillTask)
            XCTAssertTrue(controller.packageCatalogBackfillErrors.isEmpty)
            XCTAssertNil(controller.packageCatalogError)
            XCTAssertNil(controller.actionError)
            consent.isGranted = true
            await controller.start()
        }

        let retried = await waitUntil { (try? database.isComplete(sources[0])) == true && !controller.isBackfillingPackages }
        XCTAssertTrue(retried)
        XCTAssertEqual(client.fetched, [package.manifest.id, package.manifest.id])
        XCTAssertTrue(controller.packageCatalogBackfillErrors.isEmpty)
        XCTAssertNil(controller.packageCatalogError)
        XCTAssertNil(controller.actionError)
    }

    private func makeController(
        _ client: HeldRepositoryClient, sources: [VerifiedSnapshot], consent: SwitchableConsent = SwitchableConsent(),
        packageCatalog: (any PackageCatalogStoring)? = nil,
    ) async throws -> AutomationController {
        let store = AutomationStore(fileURL: directory.appending(path: "catalog.json"))
        for snapshot in sources {
            _ = try await store.accept(snapshot, acknowledgeUnverified: true, now: AutomationFixtures.now)
        }
        let controller = AutomationController(
            store: store, client: client, executor: FakeScriptRunner(), clock: { AutomationFixtures.now },
            packageCatalog: packageCatalog, hasCaptureConsent: { consent.isGranted },
        )
        await controller.load()
        return controller
    }

    /// An unsigned source at its own address. They are listed by address, as they share a name.
    private func source(_ name: String, packages: [PluginPackage]) throws -> VerifiedSnapshot {
        let index: JSONValue = .object([
            "schemaVersion": .integer(1), "id": .string("11111111-1111-4111-8111-111111111111"),
            "name": .string("Example Repo"), "sequence": .integer(1),
            "issuedAt": .string(AutomationFixtures.iso(AutomationFixtures.now.addingTimeInterval(-60))),
            "expiresAt": .string(AutomationFixtures.iso(AutomationFixtures.now.addingTimeInterval(86_400))),
            "plugins": .array(packages.map(AutomationFixtures.entry)),
        ])
        let envelope: JSONValue = try .object([
            "schemaVersion": .integer(1), "payload": .string(index.data().base64EncodedString()),
        ])
        let url = try RepositoryURL(parsing: "https://\(name).example.com/repository.json")
        return try RepositoryEnvelope.verify(envelope: envelope.data(), url: url, now: AutomationFixtures.now)
    }
}

private final class SwitchableConsent: @unchecked Sendable {
    private let lock = NSLock()
    private var granted = true

    var isGranted: Bool {
        get { lock.withLock { granted } }
        set { lock.withLock { granted = newValue } }
    }
}

/// Holds requests until released, whether or not their task is cancelled. A cancelled one then fails as a transfer
/// does, without a `CancellationError`.
private final class HeldRepositoryClient: RepositoryFetching, @unchecked Sendable {
    private let lock = NSLock()
    private let snapshots: [RepositoryURL: VerifiedSnapshot]
    private let packages: [UUID: PluginPackage]
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private var previewURLs: [RepositoryURL] = []
    private var packageIDs: [UUID] = []
    private var holdsPreviews = false
    private var holdsPackages = false

    init(snapshots: [VerifiedSnapshot], packages: [PluginPackage] = []) {
        self.snapshots = Dictionary(uniqueKeysWithValues: snapshots.map { ($0.url, $0) })
        self.packages = Dictionary(uniqueKeysWithValues: packages.map { ($0.manifest.id, $0) })
    }

    var holdPreviews: Bool {
        get { lock.withLock { holdsPreviews } }
        set { lock.withLock { holdsPreviews = newValue } }
    }

    var holdPackages: Bool {
        get { lock.withLock { holdsPackages } }
        set { lock.withLock { holdsPackages = newValue } }
    }

    var previewed: [RepositoryURL] {
        lock.withLock { previewURLs }
    }

    var fetched: [UUID] {
        lock.withLock { packageIDs }
    }

    func releaseFirst() {
        lock.withLock { waiters.isEmpty ? nil : waiters.removeFirst() }?.resume()
    }

    /// Also lets every later request through.
    func releaseAll() {
        let held = lock.withLock {
            holdsPreviews = false
            holdsPackages = false
            defer { waiters = [] }
            return waiters
        }
        for waiter in held { waiter.resume() }
    }

    func preview(url: RepositoryURL, now: Date) async throws -> VerifiedSnapshot {
        await hold(if: \.holdsPreviews) { previewURLs.append(url) }
        if Task.isCancelled { throw URLError(.cancelled) }
        guard let snapshot = snapshots[url] else { throw URLError(.badURL) }
        return snapshot
    }

    func fetchPackage(entry: IndexEntry, from snapshot: VerifiedSnapshot) async throws -> PluginPackage {
        await hold(if: \.holdsPackages) { packageIDs.append(entry.id) }
        if Task.isCancelled { throw URLError(.cancelled) }
        guard let package = packages[entry.id] else { throw AutomationError.metadataMismatch }
        return package
    }

    private func hold(if isHeld: KeyPath<HeldRepositoryClient, Bool>, record: () -> Void) async {
        await withCheckedContinuation { continuation in
            let resumesNow = lock.withLock {
                record()
                guard self[keyPath: isHeld] else { return true }
                waiters.append(continuation)
                return false
            }
            if resumesNow { continuation.resume() }
        }
    }
}
