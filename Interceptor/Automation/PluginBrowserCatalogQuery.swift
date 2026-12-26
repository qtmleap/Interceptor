import AutomationCore
import AutomationRepository
import Foundation
import Observation

/// Everything the rows of a Packages screen are derived from. A screen reads again when any of it changes.
struct PluginBrowserCatalogRequest: Equatable, Sendable {
    let query: String
    /// Canonical repository URL; `nil` reads every source.
    let source: String?
    let category: PackageCatalogCategoryFilter
    let revision: UInt64
    /// Also asked, because a projection that failed changes what is shown without advancing `revision`.
    let sourceGenerations: [UUID]
    let installedRevisionIDs: [String]
}

/// The rows one screen shows, read away from the main actor. Each screen owns one, so that screens which are alive side
/// by side do not overwrite each other.
@MainActor @Observable
final class PluginBrowserCatalogQuery {
    private(set) var rows: [PluginBrowserCatalogPackage] = []
    /// The request `rows` answer; `nil` until one has been answered.
    private(set) var answered: PluginBrowserCatalogRequest?
    private(set) var readError: Error?
    @ObservationIgnored private var requestGeneration: UInt64 = 0

    /// `nil` asks for nothing, and empties the screen at once.
    func load(_ request: PluginBrowserCatalogRequest?, from model: PluginBrowserModel) async {
        requestGeneration &+= 1
        let generation = requestGeneration
        guard let request else {
            (rows, answered, readError) = ([], nil, nil)
            return
        }
        let result = await model.loadCatalogPackages(request)
        // A later request owns the screen, and a cancelled one is made again when the screen returns.
        guard generation == requestGeneration, !Task.isCancelled else { return }
        (rows, answered, readError) = (result.rows, request, result.error)
    }
}

/// The projection of database rows onto what the Packages screens show.
extension PluginBrowserModel {
    func catalogRequest(query: String, source: String? = nil,
                        category: PackageCatalogCategoryFilter = .all) -> PluginBrowserCatalogRequest
    {
        PluginBrowserCatalogRequest(
            query: query, source: source, category: category, revision: controller.packageCatalogRevision,
            sourceGenerations: controller.repositories.map(\.generation),
            installedRevisionIDs: controller.scripts.map(\.id),
        )
    }

    /// Membership and search are database predicates, evaluated away from the main actor.
    func loadCatalogPackages(_ request: PluginBrowserCatalogRequest) async
        -> (rows: [PluginBrowserCatalogPackage], error: Error?)
    {
        let (records, installed) = (controller.repositories, controller.scripts)
        if let source = request.source, !records.contains(where: { $0.url.canonical == source }) { return ([], nil) }
        var rows: [PackageCatalogRow] = []
        var failure: Error?
        do {
            guard let database = controller.packageCatalog else { throw PluginBrowserError.catalogUnavailable }
            rows = try await database.loadRows(visible: records, installed: installed, query: request.query,
                                               source: request.source, category: request.category)
        } catch { failure = error }
        let isGlobal = request.source == nil && request.category == .all
        return (Self.catalogPackages(rows: rows, records: records, installed: installed,
                                     recoveringInstalled: isGlobal && Self.isBlank(request.query)), failure)
    }

    /// Reads on the calling actor. Screens use `PluginBrowserCatalogQuery` instead.
    func catalogEntries(in record: RepositoryRecord, category: PluginBrowserCategory? = nil,
                        query: String = "") -> [IndexEntry]
    {
        guard let current = currentRecord(record) else { return [] }
        let filter: PackageCatalogCategoryFilter = category.map { .category($0.name) } ?? .all
        let entries = Self.entriesByID(current)
        return databaseRows(query: query, source: current.url.canonical, category: filter).compactMap {
            entries[$0.manifestID]
        }
    }

    /// Reads on the calling actor. Screens use `PluginBrowserCatalogQuery` instead.
    func catalogPackages(in record: RepositoryRecord, category: PluginBrowserCategory,
                         query: String = "") -> [PluginBrowserCatalogPackage]
    {
        guard let current = currentRecord(record) else { return [] }
        let rows = databaseRows(query: query, source: current.url.canonical, category: .category(category.name))
        return Self.catalogPackages(rows: rows, records: controller.repositories, installed: controller.scripts,
                                    recoveringInstalled: false)
    }

    /// Reads on the calling actor. Screens use `PluginBrowserCatalogQuery` instead.
    func catalogPackages(query: String = "") -> [PluginBrowserCatalogPackage] {
        let rows = databaseRows(query: query, source: nil, category: .all)
        return Self.catalogPackages(rows: rows, records: controller.repositories, installed: controller.scripts,
                                    recoveringInstalled: Self.isBlank(query))
    }

    private nonisolated static func isBlank(_ query: String) -> Bool {
        query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private nonisolated static func entriesByID(_ record: RepositoryRecord) -> [UUID: IndexEntry] {
        Dictionary((record.snapshot?.index.plugins ?? []).map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
    }

    /// `recoveringInstalled` also lists the installed repository packages `rows` miss, so that a failure of the display
    /// store does not hide them from being managed. Search and source or category membership stay database operations.
    nonisolated static func catalogPackages(
        rows: [PackageCatalogRow], records: [RepositoryRecord], installed: [InstalledRevision],
        recoveringInstalled: Bool,
    ) -> [PluginBrowserCatalogPackage] {
        let recordsBySource = Dictionary(records.map { ($0.url.canonical, $0) }, uniquingKeysWith: { first, _ in first })
        let entries = recordsBySource.mapValues(entriesByID)
        let selected = Dictionary(installed.map { (PluginBrowserFamilyID($0), $0) }, uniquingKeysWith: { first, _ in first })
        var listed = rows.map { row in
            let family = PluginBrowserFamilyID(source: row.source, manifestID: row.manifestID)
            return PluginBrowserCatalogPackage(id: family,
                                               entry: entries[row.source]?[row.manifestID],
                                               record: recordsBySource[row.source], installed: selected[family],
                                               name: row.name, version: row.version, author: row.author, summary: row.summary)
        }
        guard recoveringInstalled else { return listed }
        let returned = Set(listed.map(\.id))
        let recovery: [PluginBrowserCatalogPackage] = installed.compactMap { revision in
            guard case .repository = revision.provenance.origin else { return nil }
            let family = PluginBrowserFamilyID(revision)
            guard !returned.contains(family) else { return nil }
            let manifest = revision.package.manifest
            return PluginBrowserCatalogPackage(id: family,
                                               entry: entries[family.source]?[family.manifestID],
                                               record: recordsBySource[family.source], installed: revision, name: manifest.name,
                                               version: manifest.version, author: manifest.author, summary: manifest.summary)
        }
        guard !recovery.isEmpty else { return listed }
        listed += recovery
        return listed.sorted {
            let order = $0.name.localizedStandardCompare($1.name)
            if order != .orderedSame { return order == .orderedAscending }
            if $0.id.source != $1.id.source { return $0.id.source < $1.id.source }
            return $0.id.manifestID.uuidString < $1.id.manifestID.uuidString
        }
    }
}
