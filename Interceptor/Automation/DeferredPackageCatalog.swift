import AutomationCore
import Foundation
import Observation

/// A package catalog that is still being opened. Until it is, reads on the main actor find nothing and everything else
/// waits; once an open failed, both throw why, until `retryOpen` starts another. The reads are observed, so screens that
/// made one are drawn again when an open settles.
@MainActor @Observable
final class DeferredPackageCatalog: PackageCatalogStoring {
    private enum State {
        case opening
        case ready(any PackageCatalogStoring)
        case failed(any Error)
    }

    private var state = State.opening
    @ObservationIgnored private let open: @Sendable () async throws -> any PackageCatalogStoring
    /// The latest attempt. An earlier one no longer says anything about the store.
    @ObservationIgnored private var opening: Task<any PackageCatalogStoring, any Error>

    /// Starts `open` at once. It must do its work away from the main actor, and must never remove what is stored.
    init(open: @escaping @Sendable () async throws -> any PackageCatalogStoring) {
        self.open = open
        opening = Self.attempt(open)
        publishOutcome()
    }

    private static func attempt(
        _ open: @escaping @Sendable () async throws -> any PackageCatalogStoring,
    ) -> Task<any PackageCatalogStoring, any Error> {
        Task.detached(priority: .userInitiated) { try await open() }
    }

    /// Publishes how the latest attempt ends even when nobody waits for it.
    private func publishOutcome() {
        Task { [weak self] in _ = try? await self?.opened() }
    }

    /// The store, published before anyone who waited for it goes on.
    private func opened() async throws -> any PackageCatalogStoring {
        let attempt = opening
        do {
            let database = try await attempt.value
            if attempt == opening, case .opening = state { state = .ready(database) }
            return database
        } catch {
            if attempt == opening, case .opening = state { state = .failed(error) }
            throw error
        }
    }

    var openError: (any Error)? {
        if case let .failed(error) = state { error } else { nil }
    }

    /// Opens again if the latest attempt failed, and otherwise waits for it. Callers meanwhile share the one attempt.
    func retryOpen() async throws {
        if case .failed = state {
            state = .opening
            opening = Self.attempt(open)
            publishOutcome()
        }
        _ = try await opened()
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

    func loadRows(visible: [RepositoryRecord], installed: [InstalledRevision], query: String, source: String?,
                  category: PackageCatalogCategoryFilter) async throws -> [PackageCatalogRow]
    {
        try await opened().loadRows(visible: visible, installed: installed, query: query, source: source, category: category)
    }

    func incompleteSnapshots(_ snapshots: [VerifiedSnapshot]) async throws -> [VerifiedSnapshot] {
        try await opened().incompleteSnapshots(snapshots)
    }

    func loadReusableBytes(sha256s: [String]) async throws -> [String: Data] {
        try await opened().loadReusableBytes(sha256s: sha256s)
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
