import AutomationCore
import Foundation
import SwiftData

/// Serialized writer. Contexts are created on this actor's executor and never leave it; writes never await.
actor PackageCatalogWriter {
    private let container: ModelContainer
    private let now: @Sendable () -> Date
    private let leaseDuration: TimeInterval
    /// Protected again after a write, as that adds files. `nil` for a store in memory.
    private let protectedDirectory: URL?
    private var lastReceipt: UInt64?
    /// Protect the newest published projection if another cleanup delivers an older Core read.
    private var synchronizedSnapshots = Set<String>()
    /// A live publisher owns its staged bytes until it explicitly finishes, even across suspension.
    /// Persisted leases from an earlier process have no live owner and can expire normally.
    private var activeLeaseIDs = Set<UUID>()

    init(container: ModelContainer, now: @escaping @Sendable () -> Date, leaseDuration: TimeInterval, protectedDirectory: URL?) {
        self.container = container
        self.now = now
        self.leaseDuration = leaseDuration
        self.protectedDirectory = protectedDirectory
    }

    private func protectFiles() throws {
        if let protectedDirectory { try PackageCatalogFileProtection.protectContents(of: protectedDirectory) }
    }

    private func makeContext() -> ModelContext {
        let context = ModelContext(container)
        context.autosaveEnabled = false
        return context
    }

    func stage(_ snapshot: VerifiedSnapshot, packages: [PluginPackage], leaseID: UUID) throws {
        let plugins = snapshot.index.plugins
        guard plugins.count <= Limits.plugins, packages.count == plugins.count else { throw PackageCatalogError.invalidSnapshot }
        let byID = Dictionary(packages.map { ($0.manifest.id, $0) }, uniquingKeysWith: { first, _ in first })
        guard byID.count == packages.count else { throw PackageCatalogError.invalidSnapshot }

        // Everything is checked and mapped before any row is written; nothing here can reach the network.
        var staged: [(entry: IndexEntry, presentation: PluginPackagePresentation, package: PluginPackage)] = []
        for entry in plugins {
            guard let package = byID[entry.id] else { throw PackageCatalogError.invalidSnapshot }
            let manifest = package.manifest
            guard package.bytes.count == entry.size, package.bytes.count <= Limits.package, package.revision == entry.sha256,
                  manifest.name == entry.name, manifest.version == entry.version,
                  entry.author == nil || entry.author == manifest.author,
                  entry.summary == nil || entry.summary == manifest.summary,
                  entry.category == nil || entry.category == manifest.category
            else { throw PackageCatalogError.contentMismatch }
            staged.append((entry, PluginPackagePresentation(package), package))
        }

        let context = makeContext()
        let snapshotKey = PackageCatalogKeys.snapshot(snapshot)
        try ensureSnapshot(snapshot, key: snapshotKey, in: context)
        let existing = try Dictionary(
            context.fetch(FetchDescriptor<CatalogEntryModel>(predicate: #Predicate { $0.snapshotKey == snapshotKey })).map { ($0.key, $0) },
            uniquingKeysWith: { first, _ in first },
        )
        for item in staged {
            try storeContent(item.package, presentation: item.presentation, in: context)
            let key = PackageCatalogKeys.entry(snapshotKey: snapshotKey, id: item.entry.id)
            if let model = existing[key] {
                if !model.complete { model.complete = true }
            } else {
                context.insert(CatalogEntryModel(snapshotKey: snapshotKey, snapshot: snapshot, entry: item.entry, complete: true))
            }
        }
        let leaseKey = leaseID.uuidString + "|" + snapshotKey
        let expiry = now().addingTimeInterval(leaseDuration)
        if let lease = try context.fetch(FetchDescriptor<CatalogLeaseModel>(predicate: #Predicate { $0.key == leaseKey })).first {
            lease.expiresAt = expiry
        } else {
            context.insert(CatalogLeaseModel(leaseID: leaseID, snapshotKey: snapshotKey, expiresAt: expiry))
        }
        try context.save()
        activeLeaseIDs.insert(leaseID)
        try protectFiles()
    }

    func synchronize(visible: [RepositoryRecord], installed: [InstalledRevision], receipt: UInt64) throws {
        if let lastReceipt, receipt < lastReceipt { return }
        let selected = PackageCatalogKeys.selectedInstalled(installed)
        let sources = visible.compactMap { record -> (RepositoryRecord, VerifiedSnapshot, String)? in
            guard let snapshot = record.snapshot, let key = PackageCatalogKeys.snapshot(record) else { return nil }
            return (record, snapshot, key)
        }

        let context = makeContext()
        var available = try availableContent(
            for: sources.flatMap { $0.1.index.plugins.map(\.sha256) } + selected.values.map(\.package.revision), in: context,
        )
        var visibleFamilies = Set<String>()
        for (record, snapshot, snapshotKey) in sources {
            try ensureSnapshot(snapshot, key: snapshotKey, in: context)
            let existing = try Dictionary(
                context.fetch(FetchDescriptor<CatalogEntryModel>(predicate: #Predicate { $0.snapshotKey == snapshotKey })).map { ($0.key, $0) },
                uniquingKeysWith: { first, _ in first },
            )
            for entry in snapshot.index.plugins {
                let family = PackageCatalogKeys.family(source: record.url.canonical, id: entry.id)
                visibleFamilies.insert(family)
                let installedRevision = selected[family]
                // Selected bytes can also repair present-but-corrupt content offline.
                if let installedRevision, installedRevision.package.revision == entry.sha256 {
                    try storeContent(installedRevision.package, presentation: PluginPackagePresentation(installedRevision.package), in: context)
                    available.insert(entry.sha256)
                }
                let key = PackageCatalogKeys.entry(snapshotKey: snapshotKey, id: entry.id)
                let model: CatalogEntryModel
                if let found = existing[key] {
                    model = found
                } else {
                    model = CatalogEntryModel(snapshotKey: snapshotKey, snapshot: snapshot, entry: entry, complete: false)
                    context.insert(model)
                }
                model.project(entry, installed: installedRevision)
                let complete = available.contains(entry.sha256)
                if model.complete != complete { model.complete = complete }
            }
        }

        // Installed repository packages without a visible source entry stay globally listed, identified by source + UUID.
        for orphan in try context.fetch(FetchDescriptor<CatalogEntryModel>(predicate: #Predicate { $0.snapshotKey == "" })) {
            context.delete(orphan)
        }
        for (family, revision) in selected where !visibleFamilies.contains(family) {
            guard case let .repository(url, _) = revision.provenance.origin else { continue }
            context.insert(CatalogEntryModel(orphan: revision, source: url.canonical))
        }
        try context.save()
        lastReceipt = receipt
        synchronizedSnapshots = Set(sources.map(\.2))
        try protectFiles()
    }

    func finish(leaseID: UUID, visible: [RepositoryRecord]) throws {
        let context = makeContext()
        let current = now()
        var protected = Set(visible.compactMap(PackageCatalogKeys.snapshot)).union(synchronizedSnapshots)
        for lease in try context.fetch(FetchDescriptor<CatalogLeaseModel>()) {
            if lease.leaseID == leaseID || (!activeLeaseIDs.contains(lease.leaseID) && lease.expiresAt <= current) {
                context.delete(lease)
            } else {
                protected.insert(lease.snapshotKey)
            }
        }
        for snapshot in try context.fetch(FetchDescriptor<CatalogSnapshotModel>()) where !protected.contains(snapshot.key) {
            context.delete(snapshot)
        }
        var referenced = Set<String>()
        for entry in try context.fetch(FetchDescriptor<CatalogEntryModel>()) {
            if entry.snapshotKey == PackageCatalogKeys.orphan || protected.contains(entry.snapshotKey) {
                referenced.insert(entry.sha256)
            } else {
                context.delete(entry)
            }
        }
        for content in try context.fetch(FetchDescriptor<CatalogContentModel>()) where !referenced.contains(content.sha256) {
            context.delete(content)
        }
        for detail in try context.fetch(FetchDescriptor<CatalogDetailModel>()) where !referenced.contains(detail.sha256) {
            context.delete(detail)
        }
        try context.save()
        activeLeaseIDs.remove(leaseID)
    }

    // MARK: Helpers

    private func ensureSnapshot(_ snapshot: VerifiedSnapshot, key: String, in context: ModelContext) throws {
        guard try context.fetchCount(FetchDescriptor<CatalogSnapshotModel>(predicate: #Predicate { $0.key == key })) == 0 else { return }
        context.insert(CatalogSnapshotModel(key: key, sourceURL: snapshot.url.canonical, repositoryID: snapshot.index.id,
                                            digest: snapshot.payloadDigest, entryCount: snapshot.index.plugins.count, createdAt: now()))
    }

    /// Digests that already have both raw bytes and typed detail stored.
    private func availableContent(for digests: [String], in context: ModelContext) throws -> Set<String> {
        let wanted = Array(Set(digests))
        guard !wanted.isEmpty else { return [] }
        var contentDescriptor = FetchDescriptor<CatalogContentModel>(predicate: #Predicate { wanted.contains($0.sha256) })
        contentDescriptor.propertiesToFetch = [\.sha256]
        var detailDescriptor = FetchDescriptor<CatalogDetailModel>(predicate: #Predicate { wanted.contains($0.sha256) })
        detailDescriptor.propertiesToFetch = [\.sha256]
        let contents = try Set(context.fetch(contentDescriptor).map(\.sha256))
        let details = try Set(context.fetch(detailDescriptor).map(\.sha256))
        return contents.intersection(details)
    }

    private func storeContent(_ package: PluginPackage, presentation: PluginPackagePresentation, in context: ModelContext) throws {
        let sha = package.revision
        if let raw = try context.fetch(FetchDescriptor<CatalogContentModel>(predicate: #Predicate { $0.sha256 == sha })).first {
            if raw.bytes != package.bytes { raw.bytes = package.bytes }
            if raw.size != package.bytes.count { raw.size = package.bytes.count }
        } else {
            context.insert(CatalogContentModel(sha256: sha, bytes: package.bytes))
        }
        if let detail = try context.fetch(FetchDescriptor<CatalogDetailModel>(predicate: #Predicate { $0.sha256 == sha })).first {
            if (try? detail.presentation()) != presentation { try detail.project(presentation) }
        } else {
            try context.insert(CatalogDetailModel(sha256: sha, presentation: presentation))
        }
    }
}
