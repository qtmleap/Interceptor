import CryptoKit
import Foundation
import Mudmouth
import os
import SwiftyLogger

/// Aggregated outcomes shared by the tunnel (writer) and the app (reader). Writes are coalesced off the caller's
/// thread, merged into the file on disk and atomic. A lock file beside it keeps a clear, a publication and a read of the
/// two processes apart. Losing diagnostics is acceptable, so failures to record are ignored; failures to erase are thrown.
/// Outcomes that could not be published stay buffered and are tried again.
final class PluginExecutionDiagnosticsStore: @unchecked Sendable {
    static let maxEntries = 64
    /// Seconds a locked operation waits for another holder of the lock, which may be a suspended or stuck process.
    static let defaultLockTimeout: TimeInterval = 5
    /// Retries of a failed publication made without another `record`, each waiting twice as long as the one before.
    static let maxRetries = 3

    /// Where the outcomes are kept.
    enum StorageBacking: Equatable, Sendable {
        case file(URL)
        /// The shared container cannot be reached, so what it holds cannot be erased.
        case unavailable
        /// Deliberately keeps nothing, for tests and previews.
        case disabled
    }

    static let shared = PluginExecutionDiagnosticsStore(
        sharedFileURL: { AutomationSharedConfiguration.diagnosticsFileURL() },
        isRecordingAllowed: { CaptureAuthorization.isGranted },
    )

    /// Revision IDs embed a source URL and can be long, so a fixed-size digest is stored. Writer and reader share this.
    static func key(forRevision revisionID: String) -> String {
        SHA256.hash(data: Data(revisionID.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    /// Asked once per operation, so that its files and their lock always agree.
    private let resolveStorage: @Sendable () -> StorageBacking
    private let flushDelay: TimeInterval
    let isRecordingAllowed: @Sendable () -> Bool
    private let queue: DispatchQueue
    /// For reading and writing; a clear is given its own.
    private let lockTimeout: TimeInterval
    /// What a buffered outcome is merged by. Outcomes of different clears are never merged: which clear is the later one
    /// cannot be told once the files were damaged.
    private struct Buffered: Hashable {
        /// The latest clear when the outcome was recorded.
        let clear: ClearMarker
        let subject: PluginDiagnosticSubject
    }

    /// What `record` leaves for `queue` to take in.
    private let ingress = PluginDiagnosticsIngress()
    // Both are confined to `queue`. Outcomes not yet written.
    private var pending: [Buffered: PluginDiagnosticEntry] = [:]
    private var isFlushScheduled = false
    private var retryCount = 0
    private let publicationFailure = OSAllocatedUnfairLock<(any Error)?>(initialState: nil)
    /// Set by `flush(timeout:)` until its own write ends. No publication waits for the lock past it.
    private let flushDeadline = OSAllocatedUnfairLock<(id: UUID, instant: ContinuousClock.Instant)?>(initialState: nil)
    /// Tests replace it to stand in for a slow filesystem. Run under the lock, ahead of a publication.
    let willPublish = OSAllocatedUnfairLock<@Sendable () -> Void>(initialState: {})
    /// The latest clear read on `queue`, for `record` to take without reading a file.
    let knownClear = OSAllocatedUnfairLock<ClearMarker?>(initialState: nil)
    /// Tests replace it to stand in for a stalled filesystem. Run ahead of each read of the clear for an outcome.
    let willReadClear = OSAllocatedUnfairLock<@Sendable () -> Void>(initialState: {})

    /// Why the latest publication failed, whose outcomes are still buffered. `nil` once they are published or discarded.
    var publicationError: (any Error)? {
        publicationFailure.withLock { $0 }
    }

    /// Tests inject `queue` to hold the writer back.
    private init(
        resolveStorage: @escaping @Sendable () -> StorageBacking, flushDelay: TimeInterval,
        isRecordingAllowed: @escaping @Sendable () -> Bool, queue: DispatchQueue, lockTimeout: TimeInterval,
    ) {
        self.lockTimeout = lockTimeout
        self.queue = queue
        self.resolveStorage = resolveStorage
        self.flushDelay = flushDelay
        self.isRecordingAllowed = isRecordingAllowed
        // Read ahead, so that the first outcomes already know the latest clear.
        queue.async { [self] in _ = readRecordingClear() }
    }

    convenience init(
        storage: StorageBacking, flushDelay: TimeInterval = 1, isRecordingAllowed: @escaping @Sendable () -> Bool = { true },
        queue: DispatchQueue = DispatchQueue(label: "PluginExecutionDiagnosticsStore", qos: .utility),
        lockTimeout: TimeInterval = defaultLockTimeout,
    ) {
        self.init(
            resolveStorage: { storage }, flushDelay: flushDelay, isRecordingAllowed: isRecordingAllowed, queue: queue,
            lockTimeout: lockTimeout,
        )
    }

    /// A file in the shared container, which may be unreachable at first. `sharedFileURL` is asked again until it
    /// answers; outcomes recorded before that are dropped, and a clear fails.
    convenience init(
        sharedFileURL: @escaping @Sendable () -> URL?, flushDelay: TimeInterval = 1,
        isRecordingAllowed: @escaping @Sendable () -> Bool = { true },
        queue: DispatchQueue = DispatchQueue(label: "PluginExecutionDiagnosticsStore", qos: .utility),
        lockTimeout: TimeInterval = defaultLockTimeout,
    ) {
        let found = OSAllocatedUnfairLock<URL?>(initialState: nil)
        self.init(
            resolveStorage: {
                guard let url = found.withLock({ $0 }) ?? sharedFileURL() else { return .unavailable }
                found.withLock { $0 = url }
                return .file(url)
            },
            flushDelay: flushDelay, isRecordingAllowed: isRecordingAllowed, queue: queue, lockTimeout: lockTimeout,
        )
    }

    convenience init(
        fileURL: URL, flushDelay: TimeInterval = 1, isRecordingAllowed: @escaping @Sendable () -> Bool = { true },
        queue: DispatchQueue = DispatchQueue(label: "PluginExecutionDiagnosticsStore", qos: .utility),
        lockTimeout: TimeInterval = defaultLockTimeout,
    ) {
        self.init(
            storage: .file(fileURL), flushDelay: flushDelay, isRecordingAllowed: isRecordingAllowed, queue: queue,
            lockTimeout: lockTimeout,
        )
    }

    private var fileURL: URL? {
        guard case let .file(url) = resolveStorage() else { return nil }
        return url
    }

    /// Erases every outcome, blocking the caller. Starting a new clear epoch also discards what another process still has
    /// buffered. Throws `SharedStoreLockError.lockTimeout` when the files stay locked for `timeout` seconds.
    func clear(timeout: TimeInterval = defaultLockTimeout) throws {
        try queue.sync { try erase(lockTimeout: timeout) }
    }

    /// `clear` without blocking the caller, for the main actor. Time queued behind earlier work of this store counts
    /// against `timeout`, but does not cut that work short: it may wait for the lock up to the store's own timeout
    /// before this clear gets at least one attempt. `step` is run around the part that takes the lock, on the thread
    /// that does, and may keep it from beginning by throwing. `shouldCancel` calls off the wait for the lock, and is asked
    /// once more when it is held: it throws `SharedStoreLockError.cancelled` with the files as they were.
    func clearAsync(
        timeout: TimeInterval = defaultLockTimeout,
        shouldCancel: (@Sendable () -> Bool)? = nil,
        step: @escaping @Sendable (() throws -> Void) throws -> Void = { try $0() },
    ) async throws {
        let deadline = ContinuousClock.now + .seconds(timeout)
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
            queue.async(qos: .userInitiated, flags: .enforceQoS) { [self] in
                let remaining = max(0, ContinuousClock.now.duration(to: deadline) / .seconds(1))
                continuation.resume(with: Result { try step { try erase(lockTimeout: remaining, shouldCancel: shouldCancel) } })
            }
        }
    }

    /// Confined to `queue`.
    private func erase(lockTimeout: TimeInterval, shouldCancel: (() -> Bool)? = nil) throws {
        // What still waits arrived before this clear, so it goes with the rest.
        ingress.discardWaiting()
        discardPending()
        let storage = resolveStorage()
        // Reporting success here would claim a deletion that never happened.
        guard storage != .unavailable else { throw PluginExecutionDiagnosticsError.storageUnavailable }
        guard case let .file(fileURL) = storage else { return }
        try locked(fileURL, timeout: lockTimeout, shouldCancel: shouldCancel) {
            // Asked again ahead of the first change. Once begun, the clear is completed.
            if shouldCancel?() == true { throw SharedStoreLockError.cancelled }
            // A damaged marker is replaced, counting past whatever can still be read. The epoch is new either way, so
            // nothing recorded before comes back when the count starts over.
            chmod(Self.markerURL(of: fileURL).path, 0o600)
            let marked = (try? marker(of: fileURL))?.clearGeneration ?? 0
            let clear = ClearMarker.after(max(marked, (try? Self.envelope(at: fileURL))?.clearGeneration ?? 0))
            // Written before the removal, so what survives a failed removal is no longer read.
            try writeMarker(clear, of: fileURL)
            knownClear.withLock { $0 = clear }
            do {
                try FileManager.default.removeItem(at: fileURL)
            } catch CocoaError.fileNoSuchFile {
                // Nothing was recorded yet.
            }
            // Keeps the clear should the marker be lost.
            try write(Envelope(clear: clear, entries: []), to: fileURL)
        }
    }

    /// Publishes nothing and never touches a file on the calling thread, so it is safe to call on an event loop. An event
    /// submitted before a `clear` stays erased however late the queue gets to it: it is taken only under the clear known
    /// here, or under one that started before it arrived. Nothing is recorded while the marker is damaged, or while
    /// recording is not allowed: asked here as well as at publication, which cannot tell an outcome from before consent
    /// was granted again. Dropped while `PluginDiagnosticsIngress.capacity` earlier ones are still waiting.
    func record(_ subject: PluginDiagnosticSubject, _ outcome: PluginExecutionOutcome, at date: Date = .now) {
        guard isRecordingAllowed() else { return }
        let arrival = Arrival(clear: knownClear.withLock { $0 }, arrivedAt: Arrival.now())
        let submission = PluginDiagnosticsIngress.Submission(subject: subject, outcome: outcome, date: date, arrival: arrival)
        if ingress.submit(submission) { startDrainWorker() }
    }

    /// How many outcomes `record` accepted that are not taken in yet. Tests only.
    var pendingSubmissionCount: Int {
        ingress.count
    }

    private func startDrainWorker() {
        queue.async { [self] in
            drain()
            // Behind whatever was queued meanwhile, so that a steady stream does not keep a clear or a read waiting.
            if !ingress.retireWorker() { startDrainWorker() }
        }
    }

    /// Takes in what is waiting now; what arrives meanwhile is left for the worker. Confined to `queue`.
    private func drain() {
        for _ in 0 ..< ingress.count {
            guard let submission = ingress.take() else { return }
            buffer(submission)
            ingress.finishTaken()
        }
    }

    /// Confined to `queue`.
    private func buffer(_ submission: PluginDiagnosticsIngress.Submission) {
        guard let clear = readRecordingClear(), submission.arrival.belongs(to: clear) else { return }
        let subject = PluginDiagnosticSubject(
            host: String(submission.subject.host.prefix(253)),
            pluginID: submission.subject.pluginID.map(Self.key(forRevision:)),
        )
        let entry = PluginDiagnosticEntry(
            host: subject.host, pluginID: subject.pluginID,
            counts: [submission.outcome.rawValue: 1], lastAt: submission.date, lastOutcome: submission.outcome,
        )
        let key = Buffered(clear: clear, subject: subject)
        if pending[key] != nil {
            pending[key]?.merge(entry)
        } else {
            if pending.count >= Self.maxEntries, let oldest = pending.min(by: { $0.value.lastAt < $1.value.lastAt }) {
                pending[oldest.key] = nil
            }
            pending[key] = entry
        }
        scheduleFlush(after: flushDelay)
    }

    /// Confined to `queue`.
    private func readRecordingClear() -> ClearMarker? {
        willReadClear.withLock { $0 }()
        guard let fileURL, let clear = try? recordingClear(of: fileURL) else { return nil }
        knownClear.withLock { $0 = clear }
        return clear
    }

    /// Returns once earlier `record` calls are buffered, without writing them. Tests only.
    func waitForBufferedRecords() {
        queue.sync { drain() }
    }

    /// Writes anything still buffered before returning.
    func flush() {
        queue.sync {
            drain()
            write()
        }
    }

    /// `flush` for a process being stopped. Returns within `timeout`, however long the queue or the files are stuck. The
    /// lock is not waited for past it, also by a publication queued ahead. What is not written stays buffered.
    func flush(timeout: Duration) {
        let id = UUID()
        flushDeadline.withLock { $0 = (id, .now + timeout) }
        let finished = DispatchSemaphore(value: 0)
        queue.async(qos: .userInitiated, flags: .enforceQoS) { [self] in
            drain()
            write()
            // A later flush has its own deadline by now, which stays.
            flushDeadline.withLock { if $0?.id == id { $0 = nil } }
            finished.signal()
        }
        _ = finished.wait(timeout: .now() + timeout / .seconds(1))
    }

    /// Newest first. Empty also when the outcomes cannot be read; whoever has to tell the two apart uses `loadEntries`.
    func entries(shouldCancel: (() -> Bool)? = nil) -> [PluginDiagnosticEntry] {
        (try? loadEntries(shouldCancel: shouldCancel)) ?? []
    }

    /// Newest first, and empty only when nothing is recorded. Throws `PluginExecutionDiagnosticsError` when the storage is
    /// unreachable or the file is damaged, `SharedStoreLockError.lockTimeout` when the files stay locked, what reading or
    /// decoding the clear marker throws, and `CancellationError` once the calling task is cancelled or `shouldCancel`
    /// returns `true` while the lock is wanted. Outcomes still buffered then stay so.
    func loadEntries(shouldCancel: (() -> Bool)? = nil) throws -> [PluginDiagnosticEntry] {
        // Asked of the calling task by name: the block on `queue` is not promised to run as part of it.
        try withUnsafeCurrentTask { task in
            let isCancelled = { shouldCancel?() == true || task?.isCancelled == true }
            return try queue.sync {
                drain()
                write(shouldCancel: isCancelled)
                let storage = resolveStorage()
                guard storage != .unavailable else { throw PluginExecutionDiagnosticsError.storageUnavailable }
                guard case let .file(fileURL) = storage else { return [] }
                do {
                    return try locked(fileURL, timeout: lockTimeout, shouldCancel: isCancelled) {
                        // Ahead of the check, so that files naming no clear any more are noticed also when it throws.
                        let found = Result { try published(at: fileURL) }
                        // Only a reader minds a damaged file: a publication replaces it.
                        _ = try Self.intactEnvelope(at: fileURL)
                        return try found.get().entries
                    }
                } catch SharedStoreLockError.cancelled {
                    throw CancellationError()
                }
            }
        }
    }

    var lockURL: URL? {
        fileURL.map(Self.lockURL(of:))
    }

    private func scheduleFlush(after delay: TimeInterval) {
        guard !isFlushScheduled else { return }
        isFlushScheduled = true
        queue.asyncAfter(deadline: .now() + delay) { [self] in write() }
    }

    /// Forgets the buffered outcomes, which were published or are not to be.
    private func discardPending() {
        pending = [:]
        retryCount = 0
        publicationFailure.withLock { $0 = nil }
    }

    private func write(shouldCancel: (() -> Bool)? = nil) {
        isFlushScheduled = false
        guard !pending.isEmpty else { return }
        guard isRecordingAllowed() else { return discardPending() }
        // What cannot be located, locked or written stays buffered, under the clear it was recorded after.
        guard let fileURL else { return }
        let isGivenUp = { [flushDeadline] in
            shouldCancel?() == true || flushDeadline.withLock { $0.map { $0.instant <= .now } == true }
        }
        do {
            try locked(fileURL, timeout: lockTimeout, shouldCancel: isGivenUp) {
                willPublish.withLock { $0 }()
                // Consent may have been withdrawn during the wait, and the erasure that follows may have failed.
                guard isRecordingAllowed() else { return }
                try publish(to: fileURL)
            }
            // Nothing was added meanwhile: `pending` changes only on `queue`, which this is on.
            discardPending()
        } catch SharedStoreLockError.cancelled {
            // The reader that asked for this write gave up, or a stop ran out of time.
            scheduleFlush(after: flushDelay)
        } catch {
            publicationFailure.withLock { $0 = error }
            SwiftyLogger.error("Failed to publish plugin diagnostics: \(error)")
            guard retryCount < Self.maxRetries else { return }
            retryCount += 1
            scheduleFlush(after: flushDelay * Double(1 << retryCount))
        }
    }

    /// Merges the buffered outcomes of the latest clear into the file; those of another one were erased. Needs the lock.
    private func publish(to fileURL: URL) throws {
        let published = try establishEpoch(of: fileURL)
        let clear = published.clear
        knownClear.withLock { $0 = clear }
        // Puts back a missing marker, so that `record` need not read the whole file, and repairs one that is behind.
        if published.marker != clear { try writeMarker(clear, of: fileURL) }
        let current = pending.filter { $0.key.clear == clear }.map(\.value)
        guard !current.isEmpty else { return }
        var merged = Dictionary(published.entries.map { ($0.subject, $0) }) { first, _ in first }
        for entry in current {
            let subject = entry.subject
            if merged[subject] != nil {
                merged[subject]?.merge(entry)
            } else {
                merged[subject] = entry
            }
        }
        let newest = Array(merged.values.sorted { $0.lastAt > $1.lastAt }.prefix(Self.maxEntries))
        try write(Envelope(clear: clear, entries: newest), to: fileURL)
    }
}
