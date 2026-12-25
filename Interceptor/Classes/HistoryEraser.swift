import Foundation
import Mudmouth
import SwiftData

/// Deletes the capture history in bounded batches, so a large history is never held in memory at once. Every batch is
/// saved on its own under the lock the tunnel writes under, and the lock is released in between so that capture is not
/// starved. A failure rolls back that batch and keeps the earlier ones deleted.
enum HistoryEraser {
    static let batchSize = 25

    /// Stopped on request between two batches. The batches before it stay deleted.
    struct Interrupted: LocalizedError {
        var errorDescription: String? {
            String(localized: "HISTORY_DELETION_INTERRUPTED")
        }
    }

    /// Deletes the records that exist when called; what a running tunnel captures meanwhile is kept.
    /// `shouldStop` is asked before every batch. `lockURL`, `save` and `afterBatch` exist for tests.
    static func deleteAll(
        in container: ModelContainer, batchSize: Int = batchSize, lockURL: URL? = nil,
        save: @escaping (ModelContext) throws -> Void = { try $0.save() },
        shouldStop: @escaping () -> Bool = { false }, afterBatch: () throws -> Void = {},
    ) throws {
        let store = Store(container: container, lockURL: lockURL, save: save, shouldStop: shouldStop)
        // IDs rather than a count or a date: the tunnel inserts and prunes meanwhile, and its clock may be wrong.
        let ids = try store.transaction { context in
            var descriptor = FetchDescriptor<Record>(sortBy: [SortDescriptor(\.capturedAt)])
            descriptor.propertiesToFetch = [\.id]
            return try context.fetch(descriptor).map(\.id)
        }
        for start in stride(from: 0, to: ids.count, by: batchSize) {
            let batch = Array(ids[start ..< min(start + batchSize, ids.count)])
            try store.transaction { context in
                for record in try context.fetch(FetchDescriptor<Record>(predicate: #Predicate { batch.contains($0.id) })) {
                    // Delete the leaves explicitly: they hold the captured secrets.
                    let (request, response) = (record.request, record.response)
                    // Load them first. SwiftData aborts the process when a failed deletion of an object that was never
                    // loaded is rolled back ("Unexpected backing data for snapshot creation").
                    _ = (request.id, response.id)
                    context.delete(record)
                    context.delete(request)
                    context.delete(response)
                }
            }
            try afterBatch()
        }
        // Messages that lost their parent cannot be told apart from ones still in use, so they are only swept when no
        // record is left.
        try deleteOrphans(of: HTTP.Request.self, in: store, batchSize: batchSize)
        try deleteOrphans(of: HTTP.Response.self, in: store, batchSize: batchSize)
        try store.transaction { context in
            for group in try context.fetch(FetchDescriptor<RecordGroup>()) where group.records.isEmpty {
                context.delete(group)
            }
        }
    }

    private static func deleteOrphans<Model: PersistentModel>(of _: Model.Type, in store: Store, batchSize: Int) throws {
        var deleted = 0
        repeat {
            deleted = try store.transaction { context in
                guard try context.fetchCount(FetchDescriptor<Record>()) == 0 else { return 0 }
                var descriptor = FetchDescriptor<Model>()
                descriptor.fetchLimit = batchSize
                let models = try context.fetch(descriptor)
                for model in models {
                    context.delete(model)
                }
                return models.count
            }
        } while deleted > 0
    }

    private struct Store {
        let container: ModelContainer
        let lockURL: URL?
        let save: (ModelContext) throws -> Void
        let shouldStop: () -> Bool

        /// Runs `body` in a fresh context and saves it while holding the shared store lock.
        func transaction<T>(_ body: (ModelContext) throws -> T) throws -> T {
            guard !shouldStop() else { throw Interrupted() }
            return try SharedStoreLock.withLock(lockURL: lockURL) {
                try autoreleasepool {
                    let context = ModelContext(container)
                    context.autosaveEnabled = false
                    do {
                        let result = try body(context)
                        try save(context)
                        return result
                    } catch {
                        context.rollback()
                        throw error
                    }
                }
            }
        }
    }
}
