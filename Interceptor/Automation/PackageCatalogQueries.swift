import AutomationCore
import Foundation
import SwiftData

/// The reads of the package catalog that can take long, for whichever context asks: the main actor's or the writer's.
enum PackageCatalogQueries {
    static func rows(in context: ModelContext, visible: [RepositoryRecord], installed: [InstalledRevision], query: String,
                     source: String?, category: PackageCatalogCategoryFilter) throws -> [PackageCatalogRow]
    {
        let keys = visible.compactMap(PackageCatalogKeys.snapshot)
        let selected = PackageCatalogKeys.selectedInstalled(installed)
        let visibleFamilies = Set(visible.flatMap { record in
            (record.snapshot?.index.plugins ?? []).map { PackageCatalogKeys.family(source: record.url.canonical, id: $0.id) }
        })
        let normalized = PackageCatalogText.normalizedQuery(query).replacingOccurrences(of: PackageCatalogText.separator, with: "")
        let hasQuery = !normalized.isEmpty
        let filterSource = source != nil, sourceValue = source ?? ""
        var filterCategory = false, categoryValue = ""
        if case let .category(name) = category { filterCategory = true; categoryValue = name ?? "" }
        let includeOrphans = source == nil
        let orphanKey = PackageCatalogKeys.orphan

        let predicate = #Predicate<CatalogEntryModel> { entry in
            (keys.contains(entry.snapshotKey) || (includeOrphans && entry.snapshotKey == orphanKey))
                && (!filterSource || entry.sourceURL == sourceValue)
                && (!filterCategory || entry.categoryKey == categoryValue)
                && (!hasQuery || entry.searchKey.contains(normalized))
        }
        let descriptor = FetchDescriptor<CatalogEntryModel>(
            predicate: predicate,
            sortBy: [SortDescriptor(\.displayName, comparator: .localizedStandard), SortDescriptor(\.sourceURL), SortDescriptor(\.key)],
        )
        let models = try context.fetch(descriptor)

        return models.compactMap { model in
            let family = PackageCatalogKeys.family(source: model.sourceURL, id: model.entryID)
            let expected = selected[family]
            // Queries never repair or search a stale installed projection in memory.
            // The controller synchronizes it before publishing a new selected state.
            guard model.installedKey == expected?.id else { return nil }
            if model.snapshotKey == PackageCatalogKeys.orphan {
                guard expected != nil, !visibleFamilies.contains(family) else { return nil }
            }
            return model.row
        }
    }

    /// The snapshots whose packages are not all stored. Takes three fetches, however many packages there are.
    static func incomplete(_ snapshots: [VerifiedSnapshot], in context: ModelContext) throws -> [VerifiedSnapshot] {
        let keys = snapshots.map(PackageCatalogKeys.snapshot)
        let entries = try context.fetch(FetchDescriptor<CatalogEntryModel>(predicate: #Predicate { keys.contains($0.snapshotKey) }))
        let bySnapshot = Dictionary(grouping: entries, by: \.snapshotKey)
        let available = try availableContent(for: snapshots.flatMap { $0.index.plugins.map(\.sha256) }, in: context)
        return snapshots.filter { snapshot in
            let stored = bySnapshot[PackageCatalogKeys.snapshot(snapshot)] ?? []
            guard stored.count == snapshot.index.plugins.count else { return true }
            let byID = Dictionary(stored.map { ($0.entryID, $0) }, uniquingKeysWith: { first, _ in first })
            return !snapshot.index.plugins.allSatisfy { plugin in
                guard let model = byID[plugin.id] else { return false }
                return model.complete && model.sha256 == plugin.sha256 && model.size == plugin.size && available.contains(plugin.sha256)
            }
        }
    }

    /// Digests that already have both raw bytes and typed detail stored.
    static func availableContent(for digests: [String], in context: ModelContext) throws -> Set<String> {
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

    /// The stored bytes by digest. Bytes are only returned when they still hash to their address.
    static func contents(of digests: [String], in context: ModelContext) throws -> [String: Data] {
        let wanted = Array(Set(digests))
        guard !wanted.isEmpty else { return [:] }
        let models = try context.fetch(FetchDescriptor<CatalogContentModel>(predicate: #Predicate { wanted.contains($0.sha256) }))
        return models.reduce(into: [:]) { result, model in
            if Digest.sha256Hex(model.bytes) == model.sha256 { result[model.sha256] = model.bytes }
        }
    }
}

/// Reads away from the main actor. Each uses a fresh context, so it sees what was saved before.
extension PackageCatalogWriter {
    func rows(visible: [RepositoryRecord], installed: [InstalledRevision], query: String, source: String?,
              category: PackageCatalogCategoryFilter) throws -> [PackageCatalogRow]
    {
        willRead()
        return try PackageCatalogQueries.rows(in: makeContext(), visible: visible, installed: installed, query: query,
                                              source: source, category: category)
    }

    func incompleteSnapshots(_ snapshots: [VerifiedSnapshot]) throws -> [VerifiedSnapshot] {
        willRead()
        return try PackageCatalogQueries.incomplete(snapshots, in: makeContext())
    }

    func reusableBytes(sha256s: [String]) throws -> [String: Data] {
        willRead()
        return try PackageCatalogQueries.contents(of: sha256s, in: makeContext())
    }
}
