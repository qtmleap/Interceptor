//
//  DeferredPackageCatalogTests.swift
//  InterceptorTests
//
//  The package catalog is opened off the main actor, and says when it is ready.
//

import AutomationCore
@testable import Interceptor
import Observation
import os
import XCTest

@MainActor
final class DeferredPackageCatalogTests: XCTestCase {
    private var directory: URL!

    override func setUp() async throws {
        directory = URL.temporaryDirectory.appending(path: "Deferred-\(UUID().uuidString)", directoryHint: .isDirectory)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: directory)
    }

    func testTheStoreIsOpenedOffTheMainThreadAndItsReadinessIsObserved() async throws {
        let url = directory.appending(path: "PackageCatalog")
        let gate = MainActorGate()
        let openedOnMain = OSAllocatedUnfairLock<[Bool]>(initialState: [])
        let catalog = DeferredPackageCatalog {
            await gate.wait()
            return try await PackageCatalogDatabase.open(url: url, willOpen: {
                openedOnMain.withLock { $0.append(Thread.isMainThread) }
            })
        }
        await gate.entered()
        let changes = OSAllocatedUnfairLock(initialState: 0)
        // Reading before the open finds nothing rather than fail, and is told of the change.
        let rows = withObservationTracking {
            Result { try catalog.rows(visible: [], installed: [], query: "", source: nil, category: .all) }
        } onChange: {
            changes.withLock { $0 += 1 }
        }
        XCTAssertEqual(try rows.get(), [])
        XCTAssertEqual(changes.withLock { $0 }, 0)

        gate.open()
        try await catalog.waitUntilReady()

        XCTAssertEqual(openedOnMain.withLock { $0 }, [false])
        XCTAssertEqual(changes.withLock { $0 }, 1)
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.appending(path: PackageCatalogDatabase.storeName).path))
    }

    func testAWriteWaitsForTheOpenAndItsResultCanBeReadAtOnce() async throws {
        let url = directory.appending(path: "PackageCatalog")
        let package = try AutomationFixtures.package(name: "Deferred")
        let store = AutomationStore(fileURL: directory.appending(path: "catalog.json"))
        let record = try await store.accept(
            AutomationFixtures.snapshot(packages: [package]), acknowledgeUnverified: true, now: AutomationFixtures.now,
        )
        let gate = MainActorGate()
        let catalog = DeferredPackageCatalog {
            await gate.wait()
            return try await PackageCatalogDatabase.open(url: url)
        }
        await gate.entered()
        let write = Task { try await catalog.synchronize(visible: [record], installed: [], receipt: 1) }

        gate.open()
        try await write.value

        let rows = try catalog.rows(visible: [record], installed: [], query: "", source: nil, category: .all)
        XCTAssertEqual(rows.map(\.name), ["Deferred"])
    }

    func testAFailedOpenIsThrownToReadersAndWriters() async throws {
        // A file where the directory belongs.
        try Data().write(to: directory)
        let url = directory.appending(path: "PackageCatalog")
        let catalog = DeferredPackageCatalog { try await PackageCatalogDatabase.open(url: url) }

        await assertThrowsErrorAsync { try await catalog.waitUntilReady() }
        await assertThrowsErrorAsync { try await catalog.synchronize(visible: [], installed: [], receipt: 1) }
        XCTAssertThrowsError(try catalog.rows(visible: [], installed: [], query: "", source: nil, category: .all))
    }

    /// An `open` that fails the first time it is called.
    private func failingOnce(at url: URL, attempts: OSAllocatedUnfairLock<Int>)
        -> @Sendable () async throws -> any PackageCatalogStoring
    {
        {
            let attempt = attempts.withLock { $0 += 1; return $0 }
            if attempt == 1 { throw CocoaError(.fileReadUnknown) }
            return try await PackageCatalogDatabase.open(url: url)
        }
    }

    func testAFailedOpenCanBeRetriedAndItsRowsAreThenReadable() async throws {
        let attempts = OSAllocatedUnfairLock(initialState: 0)
        let record = try await acceptedRecord(packages: [AutomationFixtures.package(name: "Retried")])
        let catalog = DeferredPackageCatalog(open: failingOnce(at: directory.appending(path: "PackageCatalog"), attempts: attempts))
        await assertThrowsErrorAsync { try await catalog.waitUntilReady() }
        XCTAssertEqual((catalog.openError as? CocoaError)?.code, .fileReadUnknown)

        async let first: Void = catalog.retryOpen()
        async let second: Void = catalog.retryOpen()
        _ = try await (first, second)

        XCTAssertEqual(attempts.withLock { $0 }, 2, "Concurrent retries share one attempt")
        XCTAssertNil(catalog.openError)
        try await catalog.synchronize(visible: [record], installed: [], receipt: 1)
        XCTAssertEqual(try catalog.rows(visible: [record], installed: [], query: "", source: nil, category: .all).map(\.name), ["Retried"])
        try await catalog.retryOpen()
        XCTAssertEqual(attempts.withLock { $0 }, 2, "An open store is not opened again")
    }

    func testTheControllerProjectsTheSourcesOnceARetriedOpenSucceeds() async throws {
        let attempts = OSAllocatedUnfairLock(initialState: 0)
        let record = try await acceptedRecord(packages: [AutomationFixtures.package(name: "Projected")])
        let catalog = DeferredPackageCatalog(open: failingOnce(at: directory.appending(path: "PackageCatalog"), attempts: attempts))
        let controller = try AutomationController(
            store: AutomationStore(fileURL: directory.appending(path: "catalog.json")),
            client: FakeRepositoryClient(snapshot: XCTUnwrap(record.snapshot), packages: []), executor: FakeScriptRunner(),
            clock: { AutomationFixtures.now }, packageCatalog: catalog, automaticPackageBackfill: false,
        )
        await controller.load()
        XCTAssertNotNil(controller.packageCatalogError)
        XCTAssertNotNil(controller.packageCatalogOpenError)
        XCTAssertEqual(controller.packageCatalogRevision, 0)

        await controller.retryPackageCatalog()

        XCTAssertNil(controller.packageCatalogError)
        XCTAssertNil(controller.packageCatalogOpenError)
        XCTAssertGreaterThan(controller.packageCatalogRevision, 0)
        let rows = try catalog.rows(visible: controller.repositories, installed: [], query: "", source: nil, category: .all)
        XCTAssertEqual(rows.map(\.name), ["Projected"])
    }

    func testRowsAndCompletenessAreReadOffTheMainThread() async throws {
        let stored = try [AutomationFixtures.package(name: "Alpha"), AutomationFixtures.package(name: "Beta", id: UUID())]
        let record = try await acceptedRecord(packages: stored)
        let snapshot = try XCTUnwrap(record.snapshot)
        let readOnMain = OSAllocatedUnfairLock<[Bool]>(initialState: [])
        let url = directory.appending(path: "PackageCatalog")
        let catalog = DeferredPackageCatalog {
            try await PackageCatalogDatabase.open(url: url, willRead: { readOnMain.withLock { $0.append(Thread.isMainThread) } })
        }
        try await catalog.synchronize(visible: [record], installed: [], receipt: 1)

        var rows = try await catalog.loadRows(visible: [record], installed: [], query: "", source: nil, category: .all)
        XCTAssertEqual(rows.map(\.name), ["Alpha", "Beta"])
        XCTAssertEqual(rows.map(\.complete), [false, false])
        var incomplete = try await catalog.incompleteSnapshots([snapshot])
        XCTAssertEqual(incomplete, [snapshot])
        var bytes = try await catalog.loadReusableBytes(sha256s: stored.map(\.revision))
        XCTAssertEqual(bytes, [:])

        try await catalog.stage(snapshot, packages: stored, leaseID: UUID())

        rows = try await catalog.loadRows(visible: [record], installed: [], query: "bet", source: nil, category: .all)
        XCTAssertEqual(rows.map(\.name), ["Beta"])
        XCTAssertEqual(rows.map(\.complete), [true])
        incomplete = try await catalog.incompleteSnapshots([snapshot])
        XCTAssertEqual(incomplete, [])
        bytes = try await catalog.loadReusableBytes(sha256s: stored.map(\.revision))
        XCTAssertEqual(bytes, Dictionary(uniqueKeysWithValues: stored.map { ($0.revision, $0.bytes) }))
        XCTAssertEqual(readOnMain.withLock { $0 }, Array(repeating: false, count: 6))
    }

    private func acceptedRecord(packages: [PluginPackage]) async throws -> RepositoryRecord {
        try await AutomationStore(fileURL: directory.appending(path: "catalog.json")).accept(
            AutomationFixtures.snapshot(packages: packages), acknowledgeUnverified: true, now: AutomationFixtures.now,
        )
    }
}
