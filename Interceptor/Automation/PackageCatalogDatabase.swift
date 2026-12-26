import AutomationCore
import Foundation
import SwiftData

enum PackageCatalogCategoryFilter: Equatable, Sendable {
    case all
    /// `nil` selects uncategorized packages.
    case category(String?)
}

/// One Packages row from the database. `complete` is false for index-only (seeded) rows without stored content.
struct PackageCatalogRow: Equatable, Sendable {
    let source: String
    let repositoryID: UUID
    let payloadDigest: String
    let manifestID: UUID
    let name: String
    let version: String
    let author: String?
    let summary: String?
    let category: String?
    let complete: Bool
}

struct PackageCatalogCategory: Equatable, Sendable {
    let name: String?
    let count: Int
}

/// Persistent display/content projection of accepted repository snapshots. Never fetches, validates packages or installs.
/// Writes, and the reads that can take long, run on a serialized background writer. The synchronous reads, which views
/// make while they are drawn, use a fresh context on the main actor.
@MainActor
protocol PackageCatalogStoring: AnyObject {
    /// Returns once the store can be read and written, and throws when it cannot be opened.
    func waitUntilReady() async throws
    /// Stages one snapshot's validated packages under a lease, before the authoritative accept/refresh commit.
    func stage(_ snapshot: VerifiedSnapshot, packages: [PluginPackage], leaseID: UUID) async throws
    /// Seeds index-only rows for visible sources offline, materializes effective display fields and installed orphans.
    /// A `receipt` older than one already applied by this instance is ignored.
    func synchronize(visible: [RepositoryRecord], installed: [InstalledRevision], receipt: UInt64) async throws
    /// Releases the lease and prunes content unreferenced by `visible` and other unexpired leases.
    func finish(leaseID: UUID, visible: [RepositoryRecord]) async throws
    /// Why the store cannot be used, while the latest open of it failed. Observable where it can change.
    var openError: (any Error)? { get }
    /// Opens the store again after a failed open, leaving what is stored as it is.
    func retryOpen() async throws

    /// `rows`, read away from the main actor.
    func loadRows(visible: [RepositoryRecord], installed: [InstalledRevision], query: String, source: String?,
                  category: PackageCatalogCategoryFilter) async throws -> [PackageCatalogRow]
    /// The snapshots whose packages are not all stored.
    func incompleteSnapshots(_ snapshots: [VerifiedSnapshot]) async throws -> [VerifiedSnapshot]
    /// The stored bytes by digest, leaving out those that are not stored.
    func loadReusableBytes(sha256s: [String]) async throws -> [String: Data]

    func rows(visible: [RepositoryRecord], installed: [InstalledRevision], query: String, source: String?,
              category: PackageCatalogCategoryFilter) throws -> [PackageCatalogRow]
    func categories(in record: RepositoryRecord) throws -> [PackageCatalogCategory]
    func detail(in record: RepositoryRecord, entryID: UUID) throws -> PluginPackagePresentation?
    func packageBytes(in record: RepositoryRecord, entry: IndexEntry) throws -> Data?
    func reusableBytes(sha256: String) throws -> Data?
    func isComplete(_ snapshot: VerifiedSnapshot) throws -> Bool
}

/// For stores that are open from the start and have nowhere else to read.
extension PackageCatalogStoring {
    var openError: (any Error)? { nil }
    func waitUntilReady() async throws {}
    func retryOpen() async throws {}

    func loadRows(visible: [RepositoryRecord], installed: [InstalledRevision], query: String, source: String?,
                  category: PackageCatalogCategoryFilter) async throws -> [PackageCatalogRow]
    {
        try rows(visible: visible, installed: installed, query: query, source: source, category: category)
    }

    func incompleteSnapshots(_ snapshots: [VerifiedSnapshot]) async throws -> [VerifiedSnapshot] {
        try snapshots.filter { try !isComplete($0) }
    }

    func loadReusableBytes(sha256s: [String]) async throws -> [String: Data] {
        try sha256s.reduce(into: [:]) { result, sha256 in result[sha256] = try reusableBytes(sha256: sha256) }
    }

    func isStoredCompletely(_ snapshot: VerifiedSnapshot) async throws -> Bool {
        try await incompleteSnapshots([snapshot]).isEmpty
    }
}

/// SwiftData-backed `PackageCatalogStoring`, separate from the traffic database.
/// `url` is the directory holding `packages.store`; it is created protected and excluded from backup.
@MainActor
final class PackageCatalogDatabase: PackageCatalogStoring {
    nonisolated static let storeName = "packages.store"

    nonisolated let url: URL
    nonisolated var storeURL: URL { url.appendingPathComponent(Self.storeName) }
    private let container: ModelContainer
    private let writer: PackageCatalogWriter

    /// Opens on the calling thread, which for a migration or a large store takes long. The app uses `open` instead.
    convenience init(url: URL, inMemory: Bool = false, now: @escaping @Sendable () -> Date = { Date() },
                     leaseDuration: TimeInterval = 1800) throws
    {
        try self.init(url: url, store: Self.openStore(url: url, inMemory: inMemory, now: now, leaseDuration: leaseDuration))
    }

    private init(url: URL, store: Store) {
        self.url = url
        container = store.container
        writer = store.writer
    }

    /// Prepares the directory, opens and migrates the store and protects its files away from the main actor.
    /// `willOpen` runs where that happens, and `willRead` where an asynchronous read does. Both exist for tests.
    nonisolated static func open(url: URL, inMemory: Bool = false, now: @escaping @Sendable () -> Date = { Date() },
                                 leaseDuration: TimeInterval = 1800,
                                 willOpen: @escaping @Sendable () -> Void = {},
                                 willRead: @escaping @Sendable () -> Void = {}) async throws -> PackageCatalogDatabase
    {
        let store = try await detachedCancellable {
            willOpen()
            return try openStore(url: url, inMemory: inMemory, now: now, leaseDuration: leaseDuration, willRead: willRead)
        }
        return await PackageCatalogDatabase(url: url, store: store)
    }

    private struct Store: Sendable {
        let container: ModelContainer
        let writer: PackageCatalogWriter
    }

    private nonisolated static func openStore(url: URL, inMemory: Bool, now: @escaping @Sendable () -> Date,
                                              leaseDuration: TimeInterval,
                                              willRead: @escaping @Sendable () -> Void = {}) throws -> Store
    {
        let schema = Schema(versionedSchema: PackageCatalogSchemaV1.self)
        let configuration: ModelConfiguration
        if inMemory {
            configuration = ModelConfiguration("PackageCatalog-\(UUID().uuidString)", schema: schema, isStoredInMemoryOnly: true,
                                               cloudKitDatabase: .none)
        } else {
            try PackageCatalogFileProtection.prepareDirectory(url)
            configuration = ModelConfiguration("PackageCatalog", schema: schema, url: url.appendingPathComponent(storeName),
                                               allowsSave: true, cloudKitDatabase: .none)
        }
        // Errors propagate untouched: a failing store is never deleted, reset or recreated here.
        let container = try ModelContainer(for: schema, migrationPlan: PackageCatalogMigrationPlan.self, configurations: configuration)
        let writer = PackageCatalogWriter(container: container, now: now, leaseDuration: leaseDuration,
                                          protectedDirectory: inMemory ? nil : url, willRead: willRead)
        if !inMemory { try PackageCatalogFileProtection.protectContents(of: url) }
        return Store(container: container, writer: writer)
    }

    // MARK: Writes

    func stage(_ snapshot: VerifiedSnapshot, packages: [PluginPackage], leaseID: UUID) async throws {
        try await writer.stage(snapshot, packages: packages, leaseID: leaseID)
    }

    func synchronize(visible: [RepositoryRecord], installed: [InstalledRevision], receipt: UInt64) async throws {
        try await writer.synchronize(visible: visible, installed: installed, receipt: receipt)
    }

    func finish(leaseID: UUID, visible: [RepositoryRecord]) async throws {
        try await writer.finish(leaseID: leaseID, visible: visible)
    }

    // MARK: Reads

    private func readContext() -> ModelContext {
        let context = ModelContext(container)
        context.autosaveEnabled = false
        return context
    }

    func rows(visible: [RepositoryRecord], installed: [InstalledRevision], query: String, source: String?,
              category: PackageCatalogCategoryFilter) throws -> [PackageCatalogRow]
    {
        try PackageCatalogQueries.rows(in: readContext(), visible: visible, installed: installed, query: query,
                                       source: source, category: category)
    }

    func loadRows(visible: [RepositoryRecord], installed: [InstalledRevision], query: String, source: String?,
                  category: PackageCatalogCategoryFilter) async throws -> [PackageCatalogRow]
    {
        try await writer.rows(visible: visible, installed: installed, query: query, source: source, category: category)
    }

    func incompleteSnapshots(_ snapshots: [VerifiedSnapshot]) async throws -> [VerifiedSnapshot] {
        try await writer.incompleteSnapshots(snapshots)
    }

    func loadReusableBytes(sha256s: [String]) async throws -> [String: Data] {
        try await writer.reusableBytes(sha256s: sha256s)
    }

    func categories(in record: RepositoryRecord) throws -> [PackageCatalogCategory] {
        guard let key = PackageCatalogKeys.snapshot(record) else { return [] }
        let models = try readContext().fetch(FetchDescriptor<CatalogEntryModel>(predicate: #Predicate { $0.snapshotKey == key }))
        var counts: [String?: Int] = [:]
        for model in models { counts[model.category, default: 0] += 1 }
        return counts.map { PackageCatalogCategory(name: $0.key, count: $0.value) }.sorted {
            guard let left = $0.name else { return false }
            guard let right = $1.name else { return true }
            return left.localizedStandardCompare(right) == .orderedAscending
        }
    }

    func detail(in record: RepositoryRecord, entryID: UUID) throws -> PluginPackagePresentation? {
        guard let snapshotKey = PackageCatalogKeys.snapshot(record) else { return nil }
        let context = readContext()
        guard let entry = try entryModel(PackageCatalogKeys.entry(snapshotKey: snapshotKey, id: entryID), in: context) else { return nil }
        if entry.complete {
            let sha = entry.sha256
            if let detail = try context.fetch(FetchDescriptor<CatalogDetailModel>(predicate: #Predicate { $0.sha256 == sha })).first {
                return try detail.presentation()
            }
        }
        // Index-only: finite partial metadata from the stored index fields. No network, no validation.
        return PluginPackagePresentation(
            manifest: .init(id: entry.entryID, schemaVersion: 0, name: entry.indexName, version: entry.indexVersion,
                            author: entry.indexAuthor, summary: entry.indexSummary, category: entry.category,
                            publishedAt: nil, targetHosts: []),
            source: nil, sourceFiles: [:], manifestJSON: "", rulesByFile: [:], sourceFileNames: [], isComplete: false,
        )
    }

    func packageBytes(in record: RepositoryRecord, entry: IndexEntry) throws -> Data? {
        guard let snapshotKey = PackageCatalogKeys.snapshot(record),
              record.snapshot?.index.plugins.contains(entry) == true else { return nil }
        let context = readContext()
        guard let model = try entryModel(PackageCatalogKeys.entry(snapshotKey: snapshotKey, id: entry.id), in: context),
              model.sha256 == entry.sha256 else { return nil }
        return try content(sha256: entry.sha256, size: entry.size, in: context)
    }

    func reusableBytes(sha256: String) throws -> Data? {
        try content(sha256: sha256, size: nil, in: readContext())
    }

    func isComplete(_ snapshot: VerifiedSnapshot) throws -> Bool {
        try PackageCatalogQueries.incomplete([snapshot], in: readContext()).isEmpty
    }

    private func entryModel(_ key: String, in context: ModelContext) throws -> CatalogEntryModel? {
        try context.fetch(FetchDescriptor<CatalogEntryModel>(predicate: #Predicate { $0.key == key })).first
    }

    /// Bytes are only returned when they still hash to their address; callers revalidate against the trusted index anyway.
    private func content(sha256: String, size: Int?, in context: ModelContext) throws -> Data? {
        guard let model = try context.fetch(FetchDescriptor<CatalogContentModel>(predicate: #Predicate { $0.sha256 == sha256 })).first,
              size == nil || model.bytes.count == size, Digest.sha256Hex(model.bytes) == sha256 else { return nil }
        return model.bytes
    }
}
