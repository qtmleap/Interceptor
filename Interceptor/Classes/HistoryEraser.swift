import Foundation
import Mudmouth
import SwiftData

/// Deletes the capture history in bounded batches, so a large history is never held in memory at once. Every batch is
/// saved on its own under the lock the tunnel writes under, and the lock is left free for a moment in between so that
/// capture is not starved. A failure rolls back that batch and keeps the earlier ones deleted.
enum HistoryEraser {
    static let batchSize = 25
    /// Seconds each transaction waits for the lock at most, so that a holder that is stuck cannot hold up the deletion.
    static let lockTimeout: TimeInterval = 5
    /// Seconds the lock is left free between two transactions. A waiting writer only looks for a free lock every 10 ms,
    /// so it would miss a release that is taken back at once.
    static let interBatchPause: TimeInterval = 0.02
    /// Seconds of background time below which no further transaction is begun.
    static let backgroundTimeMargin: TimeInterval = 5

    /// Stopped on request between two batches. The batches before it stay deleted.
    struct Interrupted: LocalizedError {
        var errorDescription: String? {
            String(localized: "HISTORY_DELETION_INTERRUPTED")
        }
    }

    /// Deletes the records that exist when called; what a running tunnel captures meanwhile is kept. An exchange that
    /// was captured before but is still waiting to be saved is dropped: the erasure epoch advances before anything is
    /// looked up, and nothing is deleted when it cannot.
    /// `shouldStop` and whether `remainingTime` is below `backgroundTimeMargin` are asked before every batch, around the
    /// pause before it, while waiting for its lock and again once it is held; `Interrupted` is thrown, and no transaction
    /// is begun, when either says so. Throws `SharedStoreLockError.lockTimeout` when another holder keeps the lock for
    /// `lockTimeout` seconds. Each transaction, from its wait for the lock on, is one of `steps`.
    /// `lockURL`, `epochURL`, `save` and `afterBatch` exist for tests.
    static func deleteAll(
        in container: ModelContainer, batchSize: Int = batchSize, lockURL: URL? = nil,
        lockTimeout: TimeInterval = lockTimeout, epochURL: URL? = nil,
        save: @escaping (ModelContext) throws -> Void = { try $0.save() },
        shouldStop: @escaping () -> Bool = { false }, steps: ExpiringSteps? = nil,
        remainingTime: @escaping () -> TimeInterval = { .greatestFiniteMagnitude },
        interBatchPause: TimeInterval = interBatchPause, afterBatch: () throws -> Void = {},
    ) throws {
        let store = Store(
            container: container, lockURL: lockURL, lockTimeout: lockTimeout, interBatchPause: interBatchPause,
            save: save, shouldStop: shouldStop, steps: steps, remainingTime: remainingTime,
        )
        // IDs rather than a count or a date: the tunnel inserts and prunes meanwhile, and its clock may be wrong.
        let ids = try store.transaction { context in
            // Under the lock the tunnel saves under, so no queued exchange can be saved after the lookup.
            try HistoryErasureEpoch.advance(epochURL: epochURL)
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
        try deleteOrphans(of: \.request, in: store, batchSize: batchSize) { _ = $0.id }
        try deleteOrphans(of: \.response, in: store, batchSize: batchSize) { _ = $0.id }
        try store.transaction { context in
            for group in try context.fetch(FetchDescriptor<RecordGroup>()) where group.records.isEmpty {
                context.delete(group)
            }
        }
    }

    /// Deletes the messages no record refers to, as older versions left behind. A record and its messages are saved in
    /// one transaction under the lock, so inside one an unreferenced message has no record, however many there are.
    /// `materialize` reads a stored property of a message before it is deleted, for the reason given above.
    private static func deleteOrphans<Message: PersistentModel>(
        of message: KeyPath<Record, Message>, in store: Store, batchSize: Int, materialize: (Message) -> Void,
    ) throws {
        var deleted = 0
        repeat {
            deleted = try store.transaction { context in
                // Identifiers only, so that no message and no body is loaded to find the unreferenced ones.
                let referenced = try Set(
                    context.fetch(FetchDescriptor<Record>()).map { $0[keyPath: message].persistentModelID },
                )
                let orphans = try context.fetchIdentifiers(FetchDescriptor<Message>())
                    .lazy.filter { !referenced.contains($0) }.prefix(batchSize)
                var count = 0
                for identifier in Array(orphans) {
                    guard let orphan = context.model(for: identifier) as? Message else { continue }
                    materialize(orphan)
                    context.delete(orphan)
                    count += 1
                }
                return count
            }
        } while deleted > 0
    }

    private final class Store {
        private let container: ModelContainer
        private let lockURL: URL?
        private let lockTimeout: TimeInterval
        private let interBatchPause: TimeInterval
        private let save: (ModelContext) throws -> Void
        private let shouldStop: () -> Bool
        private let steps: ExpiringSteps?
        private let remainingTime: () -> TimeInterval
        private var hasHeldLock = false

        init(
            container: ModelContainer, lockURL: URL?, lockTimeout: TimeInterval, interBatchPause: TimeInterval,
            save: @escaping (ModelContext) throws -> Void, shouldStop: @escaping () -> Bool, steps: ExpiringSteps?,
            remainingTime: @escaping () -> TimeInterval,
        ) {
            self.container = container
            self.lockURL = lockURL
            self.lockTimeout = lockTimeout
            self.interBatchPause = interBatchPause
            self.save = save
            self.shouldStop = shouldStop
            self.steps = steps
            self.remainingTime = remainingTime
        }

        private var isOutOfTime: Bool {
            shouldStop() || remainingTime() < HistoryEraser.backgroundTimeMargin
        }

        /// Runs `body` in a fresh context and saves it while holding the shared store lock.
        func transaction<T>(_ body: (ModelContext) throws -> T) throws -> T {
            guard !isOutOfTime else { throw Interrupted() }
            // Outside the lock, and before every transaction but the first, so that no two are held back to back.
            if hasHeldLock, interBatchPause > 0 {
                Thread.sleep(forTimeInterval: interBatchPause)
                guard !isOutOfTime else { throw Interrupted() }
            }
            hasHeldLock = true
            // From here on the lock may be held, so an expiration waits until this returns.
            guard steps?.enter() != false else { throw Interrupted() }
            defer { steps?.leave() }
            // The time left too, or a long wait would be followed by a transaction begun with next to none.
            let isCalledOff = { self.isOutOfTime }
            do {
                return try SharedStoreLock.withLock(lockURL: lockURL, timeout: lockTimeout, shouldCancel: isCalledOff) {
                    // The wait for the lock may have outlasted the time there was.
                    guard !isOutOfTime else { throw Interrupted() }
                    return try autoreleasepool {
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
            } catch SharedStoreLockError.cancelled {
                throw Interrupted()
            }
        }
    }
}
