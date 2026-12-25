import Mudmouth
import Observation
import SwiftData

/// The capture history store. A store that cannot be opened is never reset without the user asking for it.
@MainActor @Observable
final class HistoryStorage {
    private(set) var container: ModelContainer?
    private(set) var failure: String?
    /// Stands in behind the recovery screen so views always have a container.
    @ObservationIgnored private(set) lazy var fallback = HistoryStorage.inMemoryContainer()

    private let openStore: @MainActor () throws -> ModelContainer
    private let resetStore: @MainActor () throws -> Void

    init(
        open: @escaping @MainActor () throws -> ModelContainer = { try ModelContainer.openShared() },
        reset: @escaping @MainActor () throws -> Void = { try ModelContainer.resetSharedStore() },
    ) {
        openStore = open
        resetStore = reset
        retry()
    }

    func retry() {
        guard container == nil else { return }
        do {
            container = try openStore()
            failure = nil
        } catch {
            failure = error.localizedDescription
        }
    }

    /// Destructive: erases the history, then opens an empty store.
    func reset() {
        do {
            try resetStore()
        } catch {
            failure = error.localizedDescription
            return
        }
        retry()
    }

    private static func inMemoryContainer() -> ModelContainer {
        let configuration = ModelConfiguration(isStoredInMemoryOnly: true, groupContainer: .none, cloudKitDatabase: .none)
        do {
            return try ModelContainer(for: RecordGroup.self, Record.self, configurations: configuration)
        } catch {
            fatalError("An in-memory store cannot be created: \(error)")
        }
    }
}
