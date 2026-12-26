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
}
