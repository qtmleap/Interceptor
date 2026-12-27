//
//  PluginBrowserCatalogQueryTests.swift
//  InterceptorTests
//
//  The Packages screens read their rows away from the main actor, and show only what was asked for last.
//

import AutomationCore
import AutomationRepository
@testable import Interceptor
import os
import XCTest

@MainActor
final class PluginBrowserCatalogQueryTests: XCTestCase {
    private var directory: URL!

    override func setUp() async throws {
        directory = URL.temporaryDirectory.appending(path: "CatalogQuery-\(UUID().uuidString)", directoryHint: .isDirectory)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: directory)
    }

    private func makeModel(_ database: any PackageCatalogStoring, sources: [VerifiedSnapshot]) async throws
        -> PluginBrowserModel
    {
        let store = AutomationStore(fileURL: directory.appending(path: "catalog.json"))
        for snapshot in sources {
            _ = try await store.accept(snapshot, acknowledgeUnverified: true, now: AutomationFixtures.now)
        }
        let controller = AutomationController(
            store: store, client: FakeRepositoryClient(snapshot: sources[0], packages: []), executor: FakeScriptRunner(),
            clock: { AutomationFixtures.now }, packageCatalog: database, automaticPackageBackfill: false,
            hasCaptureConsent: { true },
        )
        await controller.load()
        return PluginBrowserModel(controller: controller)
    }

    private func database() throws -> PackageCatalogDatabase {
        try PackageCatalogDatabase(url: directory.appending(path: "PackageCatalog"))
    }

    private func snapshot(_ names: [String]) throws -> VerifiedSnapshot {
        try AutomationFixtures.snapshot(packages: names.map { try AutomationFixtures.package(name: $0) })
    }

    func testRowsAreReadOffTheMainThread() async throws {
        let readOnMain = OSAllocatedUnfairLock<[Bool]>(initialState: [])
        let database = try await PackageCatalogDatabase.open(url: directory.appending(path: "PackageCatalog"), willRead: {
            readOnMain.withLock { $0.append(Thread.isMainThread) }
        })
        let model = try await makeModel(database, sources: [snapshot(["Alpha", "Beta"])])
        readOnMain.withLock { $0 = [] }
        let query = PluginBrowserCatalogQuery()
        XCTAssertNil(query.answered)

        let request = model.catalogRequest(query: "alp")
        await query.load(request, from: model)

        XCTAssertEqual(query.rows.map(\.name), ["Alpha"])
        XCTAssertEqual(query.answered, request)
        XCTAssertNil(query.readError)
        XCTAssertEqual(readOnMain.withLock { $0 }, [false])

        await query.load(nil, from: model)
        XCTAssertTrue(query.rows.isEmpty)
        XCTAssertNil(query.answered)
    }

    func testAnEarlierRequestThatAnswersLateIsDiscarded() async throws {
        let catalog = try GatedRowsCatalog(base: database())
        let model = try await makeModel(catalog, sources: [snapshot(["Alpha", "Beta"])])
        let query = PluginBrowserCatalogQuery()
        catalog.gatedQuery = "alpha"
        let earlier = model.catalogRequest(query: "alpha")
        let slow = Task { await query.load(earlier, from: model) }
        await catalog.gate.entered()

        let later = model.catalogRequest(query: "beta")
        await query.load(later, from: model)
        XCTAssertEqual(query.rows.map(\.name), ["Beta"])
        catalog.gate.open()
        await slow.value

        XCTAssertEqual(query.rows.map(\.name), ["Beta"])
        XCTAssertEqual(query.answered, later)
    }

    func testACancelledRequestPublishesNothing() async throws {
        let catalog = try GatedRowsCatalog(base: database())
        let model = try await makeModel(catalog, sources: [snapshot(["Alpha"])])
        let query = PluginBrowserCatalogQuery()
        catalog.gatedQuery = "alpha"
        let request = model.catalogRequest(query: "alpha")
        let load = Task { await query.load(request, from: model) }
        await catalog.gate.entered()

        load.cancel()
        catalog.gate.open()
        await load.value

        XCTAssertTrue(query.rows.isEmpty)
        XCTAssertNil(query.answered)
    }

    func testARefreshChangesTheRequestSoThatScreensReadAgain() async throws {
        let model = try await makeModel(database(), sources: [snapshot(["Alpha"])])
        let before = model.catalogRequest(query: "")
        XCTAssertEqual(model.catalogRequest(query: ""), before)

        await model.controller.refreshCatalog()

        XCTAssertNotEqual(model.catalogRequest(query: ""), before)
    }

    /// The same package in two sources, and one that no source has, each map to their own entry.
    func testEveryRowMapsToTheEntryOfItsOwnSource() async throws {
        let id = UUID()
        let first = try AutomationFixtures.snapshot(packages: [AutomationFixtures.package(name: "First", id: id)])
        let second = try otherSource([AutomationFixtures.package(name: "Second", id: id)])
        let model = try await makeModel(database(), sources: [first, second])
        let records = model.controller.repositories
        func row(_ url: RepositoryURL, _ manifestID: UUID) -> PackageCatalogRow {
            PackageCatalogRow(source: url.canonical, repositoryID: first.index.id, payloadDigest: "", manifestID: manifestID,
                              name: "", version: "", author: nil, summary: nil, category: nil, complete: false)
        }

        let rows = PluginBrowserModel.catalogPackages(
            rows: [row(second.url, id), row(first.url, id), row(first.url, UUID())],
            records: records, installed: [], recoveringInstalled: false,
        )

        XCTAssertEqual(rows.map { $0.entry?.name }, ["Second", "First", nil])
        XCTAssertEqual(rows.map { $0.record?.url }, [second.url, first.url, first.url])
    }

    private func otherSource(_ packages: [PluginPackage]) throws -> VerifiedSnapshot {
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
        let url = try RepositoryURL(parsing: "https://other.example.com/repository.json")
        return try RepositoryEnvelope.verify(envelope: envelope.data(), url: url, now: AutomationFixtures.now)
    }
}

/// Holds back the read of one query until the test lets it answer.
@MainActor
private final class GatedRowsCatalog: PackageCatalogStoring {
    let base: any PackageCatalogStoring
    let gate = MainActorGate()
    var gatedQuery: String?

    init(base: any PackageCatalogStoring) {
        self.base = base
    }

    func loadRows(visible: [RepositoryRecord], installed: [InstalledRevision], query: String, source: String?,
                  category: PackageCatalogCategoryFilter) async throws -> [PackageCatalogRow]
    {
        if query == gatedQuery { await gate.wait() }
        return try rows(visible: visible, installed: installed, query: query, source: source, category: category)
    }

    func stage(_ snapshot: VerifiedSnapshot, packages: [PluginPackage], leaseID: UUID) async throws {
        try await base.stage(snapshot, packages: packages, leaseID: leaseID)
    }

    func synchronize(visible: [RepositoryRecord], installed: [InstalledRevision], receipt: UInt64) async throws {
        try await base.synchronize(visible: visible, installed: installed, receipt: receipt)
    }

    func finish(leaseID: UUID, visible: [RepositoryRecord]) async throws {
        try await base.finish(leaseID: leaseID, visible: visible)
    }

    func rows(visible: [RepositoryRecord], installed: [InstalledRevision], query: String, source: String?,
              category: PackageCatalogCategoryFilter) throws -> [PackageCatalogRow]
    {
        try base.rows(visible: visible, installed: installed, query: query, source: source, category: category)
    }

    func categories(in record: RepositoryRecord) throws -> [PackageCatalogCategory] {
        try base.categories(in: record)
    }

    func detail(in record: RepositoryRecord, entryID: UUID) throws -> PluginPackagePresentation? {
        try base.detail(in: record, entryID: entryID)
    }

    func packageBytes(in record: RepositoryRecord, entry: IndexEntry) throws -> Data? {
        try base.packageBytes(in: record, entry: entry)
    }

    func reusableBytes(sha256: String) throws -> Data? {
        try base.reusableBytes(sha256: sha256)
    }

    func isComplete(_ snapshot: VerifiedSnapshot) throws -> Bool {
        try base.isComplete(snapshot)
    }
}
