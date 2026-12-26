import AutomationCore
import Foundation
import Observation

/// A package catalog that is still being opened. Until it is, reads find nothing and writes wait; once the open failed,
/// both throw why. The reads are observed, so screens that made one are drawn again when the open settles.
@MainActor @Observable
final class DeferredPackageCatalog: PackageCatalogStoring {
    private enum State {
        case opening
        case ready(any PackageCatalogStoring)
        case failed(Error)
    }

    private var state = State.opening
    @ObservationIgnored private let opening: Task<any PackageCatalogStoring, Error>

    /// Starts `open` at once. It must do its work away from the main actor.
    init(open: @escaping @Sendable () async throws -> any PackageCatalogStoring) {
        opening = Task.detached(priority: .userInitiated) { try await open() }
        Task { [weak self] in _ = try? await self?.opened() }
    }

    /// The store, published before anyone who waited for it goes on.
    private func opened() async throws -> any PackageCatalogStoring {
        do {
            let database = try await opening.value
            if case .opening = state { state = .ready(database) }
            return database
        } catch {
            if case .opening = state { state = .failed(error) }
            throw error
        }
    }

    /// `nil` while the store is opening.
    private func current() throws -> (any PackageCatalogStoring)? {
        switch state {
            case .opening: nil
            case let .ready(database): database
            case let .failed(error): throw error
        }
    }

    func waitUntilReady() async throws {
        _ = try await opened()
    }

    func stage(_ snapshot: VerifiedSnapshot, packages: [PluginPackage], leaseID: UUID) async throws {
        try await opened().stage(snapshot, packages: packages, leaseID: leaseID)
    }

    func synchronize(visible: [RepositoryRecord], installed: [InstalledRevision], receipt: UInt64) async throws {
        try await opened().synchronize(visible: visible, installed: installed, receipt: receipt)
    }

    func finish(leaseID: UUID, visible: [RepositoryRecord]) async throws {
        try await opened().finish(leaseID: leaseID, visible: visible)
    }

    func rows(visible: [RepositoryRecord], installed: [InstalledRevision], query: String, source: String?,
              category: PackageCatalogCategoryFilter) throws -> [PackageCatalogRow]
    {
        try current()?.rows(visible: visible, installed: installed, query: query, source: source, category: category) ?? []
    }

    func categories(in record: RepositoryRecord) throws -> [PackageCatalogCategory] {
        try current()?.categories(in: record) ?? []
    }

    func detail(in record: RepositoryRecord, entryID: UUID) throws -> PluginPackagePresentation? {
        try current()?.detail(in: record, entryID: entryID)
    }

    func packageBytes(in record: RepositoryRecord, entry: IndexEntry) throws -> Data? {
        try current()?.packageBytes(in: record, entry: entry)
    }

    func reusableBytes(sha256: String) throws -> Data? {
        try current()?.reusableBytes(sha256: sha256)
    }

    func isComplete(_ snapshot: VerifiedSnapshot) throws -> Bool {
        try current()?.isComplete(snapshot) ?? false
    }
}
