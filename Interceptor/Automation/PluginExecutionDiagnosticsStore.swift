import CryptoKit
import Foundation
import Mudmouth
import os
import SwiftyLogger

/// The only thing remembered about a run. It never carries a body, a header, a URL or an error message.
enum PluginExecutionOutcome: String, Codable, Sendable, CaseIterable {
    case executed, failed, timedOut, skippedCompressed, skippedBodyTooLarge, skippedNonJSON, rejectedBusy

    var localizationKey: String {
        "PLUGIN_OUTCOME_\(rawValue)"
    }
}

/// What an outcome belongs to. `pluginID` is nil when only the host is known. A recorder takes the full revision ID;
/// stored entries carry `PluginExecutionDiagnosticsStore.key(forRevision:)` instead.
struct PluginDiagnosticSubject: Hashable, Sendable {
    let host: String
    let pluginID: String?
}

typealias PluginDiagnosticsRecorder = @Sendable (PluginDiagnosticSubject, PluginExecutionOutcome) -> Void

struct PluginDiagnosticEntry: Codable, Equatable, Sendable {
    let host: String
    let pluginID: String?
    /// Keyed by `PluginExecutionOutcome.rawValue`.
    var counts: [String: Int]
    var lastAt: Date
    var lastOutcome: PluginExecutionOutcome

    var subject: PluginDiagnosticSubject {
        PluginDiagnosticSubject(host: host, pluginID: pluginID)
    }

    var lastOutcomeCount: Int {
        counts[lastOutcome.rawValue] ?? 0
    }

    mutating func merge(_ other: PluginDiagnosticEntry) {
        counts.merge(other.counts) { min($0, Int.max - $1) + $1 }
        if other.lastAt >= lastAt {
            lastAt = other.lastAt
            lastOutcome = other.lastOutcome
        }
    }
}

enum PluginExecutionDiagnosticsError: LocalizedError, Equatable {
    case storageUnavailable
    /// The published file is there, but holds nothing that can be read.
    case damagedFile

    var errorDescription: String? {
        switch self {
            case .storageUnavailable: String(localized: "PLUGIN_DIAGNOSTICS_STORAGE_UNAVAILABLE")
            case .damagedFile: String(localized: "PLUGIN_DIAGNOSTICS_DAMAGED")
        }
    }
}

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

    // Both are confined to `queue`. Outcomes not yet written.
    private var pending: [Buffered: PluginDiagnosticEntry] = [:]
    private var isFlushScheduled = false
    private var retryCount = 0
    private let publicationFailure = OSAllocatedUnfairLock<(any Error)?>(initialState: nil)
    /// Set while `flush(timeout:)` runs. No publication waits for the lock past it.
    private let flushDeadline = OSAllocatedUnfairLock<ContinuousClock.Instant?>(initialState: nil)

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
    /// before this clear gets at least one attempt.
    func clearAsync(timeout: TimeInterval = defaultLockTimeout) async throws {
        let deadline = ContinuousClock.now + .seconds(timeout)
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
            queue.async(qos: .userInitiated, flags: .enforceQoS) { [self] in
                let remaining = max(0, ContinuousClock.now.duration(to: deadline) / .seconds(1))
                continuation.resume(with: Result { try erase(lockTimeout: remaining) })
            }
        }
    }

    /// Confined to `queue`.
    private func erase(lockTimeout: TimeInterval) throws {
        discardPending()
        let storage = resolveStorage()
        // Reporting success here would claim a deletion that never happened.
        guard storage != .unavailable else { throw PluginExecutionDiagnosticsError.storageUnavailable }
        guard case let .file(fileURL) = storage else { return }
        try locked(fileURL, timeout: lockTimeout) {
            // A damaged marker is replaced, counting past whatever can still be read. The epoch is new either way, so
            // nothing recorded before comes back when the count starts over.
            chmod(Self.markerURL(of: fileURL).path, 0o600)
            let marked = (try? marker(of: fileURL))?.clearGeneration ?? 0
            let clear = ClearMarker.after(max(marked, (try? Self.envelope(at: fileURL))?.clearGeneration ?? 0))
            // Written before the removal, so what survives a failed removal is no longer read.
            try writeMarker(clear, of: fileURL)
            do {
                try FileManager.default.removeItem(at: fileURL)
            } catch CocoaError.fileNoSuchFile {
                // Nothing was recorded yet.
            }
            // Keeps the clear should the marker be lost.
            try write(Envelope(clear: clear, entries: []), to: fileURL)
        }
    }

    /// Publishes nothing; safe to call on an event loop. Only the small clear marker is read here, once it has an epoch:
    /// an event submitted before a `clear` must keep the clear from before it, however late the queue gets to it.
    /// Nothing is recorded while the marker is damaged, or while recording is not allowed: asked here as well as at
    /// publication, which cannot tell an outcome from before consent was granted again.
    func record(_ subject: PluginDiagnosticSubject, _ outcome: PluginExecutionOutcome, at date: Date = .now) {
        guard isRecordingAllowed() else { return }
        let subject = PluginDiagnosticSubject(
            host: String(subject.host.prefix(253)),
            pluginID: subject.pluginID.map(Self.key(forRevision:)),
        )
        guard let fileURL, let clear = try? recordingClear(of: fileURL) else { return }
        queue.async { [self] in
            let entry = PluginDiagnosticEntry(
                host: subject.host, pluginID: subject.pluginID,
                counts: [outcome.rawValue: 1], lastAt: date, lastOutcome: outcome,
            )
            let key = Buffered(clear: clear, subject: subject)
            if pending[key] != nil {
                pending[key]?.merge(entry)
            } else {
                if pending.count >= Self.maxEntries,
                   let oldest = pending.min(by: { $0.value.lastAt < $1.value.lastAt })
                {
                    pending[oldest.key] = nil
                }
                pending[key] = entry
            }
            scheduleFlush(after: flushDelay)
        }
    }

    /// Returns once earlier `record` calls are buffered, without writing them. Tests only.
    func waitForBufferedRecords() {
        queue.sync {}
    }

    /// Writes anything still buffered before returning.
    func flush() {
        queue.sync { write() }
    }

    /// `flush` for a process being stopped. The lock is waited for only until `timeout` from now, also by a publication
    /// queued ahead and already waiting. What is not written by then stays buffered.
    func flush(timeout: Duration) {
        let deadline = ContinuousClock.now + timeout
        flushDeadline.withLock { $0 = deadline }
        defer { flushDeadline.withLock { if $0 == deadline { $0 = nil } } }
        flush()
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
                write(shouldCancel: isCancelled)
                let storage = resolveStorage()
                guard storage != .unavailable else { throw PluginExecutionDiagnosticsError.storageUnavailable }
                guard case let .file(fileURL) = storage else { return [] }
                do {
                    return try locked(fileURL, timeout: lockTimeout, shouldCancel: isCancelled) {
                        // Only a reader minds a damaged file: a publication replaces it.
                        _ = try Self.intactEnvelope(at: fileURL)
                        return try published(at: fileURL).entries
                    }
                } catch SharedStoreLockError.cancelled {
                    throw CancellationError()
                }
            }
        }
    }

    /// Never removed: a new file would not exclude the holders of the old one.
    private static func lockURL(of fileURL: URL) -> URL {
        fileURL.appendingPathExtension("lock")
    }

    var lockURL: URL? {
        fileURL.map(Self.lockURL(of:))
    }

    /// Runs `body` while no other store, in this process or another, changes the files. Not re-entrant.
    func locked<T>(
        _ fileURL: URL, timeout: TimeInterval, shouldCancel: (() -> Bool)? = nil, _ body: () throws -> T,
    ) throws -> T {
        let lockURL = Self.lockURL(of: fileURL)
        try FileManager.default.createDirectory(at: lockURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        return try SharedStoreLock.withLock(lockURL: lockURL, timeout: timeout, shouldCancel: shouldCancel, body)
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
            shouldCancel?() == true || flushDeadline.withLock { $0.map { $0 <= .now } == true }
        }
        do {
            try locked(fileURL, timeout: lockTimeout, shouldCancel: isGivenUp) { try publish(to: fileURL) }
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
