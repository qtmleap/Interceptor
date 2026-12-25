import Foundation
import Mudmouth
import SwiftData

/// Deletes the capture history in bounded batches, so a large history is never held in memory at once. Every batch is
/// saved on its own: a failure rolls back that batch and keeps the earlier ones deleted.
enum HistoryEraser {
    static let batchSize = 25

    /// Deletes as many records as existed when called, oldest first, so a running tunnel cannot keep the loop going
    /// and what it captures meanwhile is kept. `afterBatch` exists for tests.
    static func deleteAll(in container: ModelContainer, batchSize: Int = batchSize, afterBatch: () throws -> Void = {}) throws {
        // A count rather than a date, so that records stamped by a wrong clock are deleted as well.
        var remaining = try ModelContext(container).fetchCount(FetchDescriptor<Record>())
        try deleteBatches(in: container, batchSize: batchSize, afterBatch: afterBatch) { context, limit in
            guard remaining > 0 else { return 0 }
            var descriptor = FetchDescriptor<Record>(sortBy: [SortDescriptor(\.capturedAt)])
            descriptor.fetchLimit = min(limit, remaining)
            let records = try context.fetch(descriptor)
            for record in records {
                // Delete the leaves explicitly: they hold the captured secrets.
                let (request, response) = (record.request, record.response)
                context.delete(record)
                context.delete(request)
                context.delete(response)
            }
            remaining -= records.count
            return records.count
        }
        // Messages that lost their parent cannot be told apart from ones still in use, so they are only swept when no
        // record is left.
        try deleteBatches(of: HTTP.Request.self, in: container, batchSize: batchSize)
        try deleteBatches(of: HTTP.Response.self, in: container, batchSize: batchSize)
        try deleteEmptyGroups(in: container)
    }

    private static func deleteBatches<Model: PersistentModel>(of _: Model.Type, in container: ModelContainer, batchSize: Int) throws {
        try deleteBatches(in: container, batchSize: batchSize) { context, limit in
            guard try context.fetchCount(FetchDescriptor<Record>()) == 0 else { return 0 }
            var descriptor = FetchDescriptor<Model>()
            descriptor.fetchLimit = limit
            let models = try context.fetch(descriptor)
            for model in models {
                context.delete(model)
            }
            return models.count
        }
    }

    /// Runs `delete` in a fresh context until it finds nothing more.
    private static func deleteBatches(in container: ModelContainer, batchSize: Int, afterBatch: () throws -> Void = {},
                                      _ delete: (ModelContext, Int) throws -> Int) throws
    {
        while try saving(in: container, { try delete($0, batchSize) }) > 0 {
            try afterBatch()
        }
    }

    private static func deleteEmptyGroups(in container: ModelContainer) throws {
        _ = try saving(in: container) { context in
            for group in try context.fetch(FetchDescriptor<RecordGroup>()) where group.records.isEmpty {
                context.delete(group)
            }
            return 0
        }
    }

    private static func saving(in container: ModelContainer, _ body: (ModelContext) throws -> Int) throws -> Int {
        try autoreleasepool {
            let context = ModelContext(container)
            context.autosaveEnabled = false
            do {
                let result = try body(context)
                try context.save()
                return result
            } catch {
                context.rollback()
                throw error
            }
        }
    }
}
