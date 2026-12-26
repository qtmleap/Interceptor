import CryptoKit
import Foundation
import Mudmouth
import os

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

    var errorDescription: String? {
        String(localized: "PLUGIN_DIAGNOSTICS_STORAGE_UNAVAILABLE")
    }
}

/// Aggregated outcomes shared by the tunnel (writer) and the app (reader). Writes are coalesced off the caller's
/// thread, merged into the file on disk and atomic. A lock file beside it keeps a clear, a publication and a read of the
/// two processes apart. Losing diagnostics is acceptable, so failures to record are ignored; failures to erase are thrown.
final class PluginExecutionDiagnosticsStore: @unchecked Sendable {
    static let maxEntries = 64
    /// Seconds a locked operation waits for another holder of the lock, which may be a suspended or stuck process.
    static let defaultLockTimeout: TimeInterval = 5
    private static let maxFileBytes = 256 * 1_024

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
    private let isRecordingAllowed: @Sendable () -> Bool
    private let queue: DispatchQueue
    /// For reading and writing; a clear is given its own.
    private let lockTimeout: TimeInterval
    /// Outcomes not yet written, with the clear generation they were recorded in.
    private struct Buffered {
        let generation: Int
        var entry: PluginDiagnosticEntry
    }

    private struct ClearMarker: Codable {
        let clearGeneration: Int
    }

    /// The published file. Entries of another generation than the marker's were written before a clear.
    private struct Envelope: Codable {
        let clearGeneration: Int
        let entries: [PluginDiagnosticEntry]
    }

    // Both are confined to `queue`.
    private var pending: [PluginDiagnosticSubject: Buffered] = [:]
    private var isFlushScheduled = false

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

    /// Erases every outcome, blocking the caller. Advancing the generation also discards what another process still has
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
        pending = [:]
        let storage = resolveStorage()
        // Reporting success here would claim a deletion that never happened.
        guard storage != .unavailable else { throw PluginExecutionDiagnosticsError.storageUnavailable }
        guard case let .file(fileURL) = storage else { return }
        try locked(fileURL, timeout: lockTimeout) {
            // A damaged marker is replaced, counting past whatever can still be read.
            let marked = (try? markedGeneration(of: fileURL)) ?? 0
            let generation = max(marked, (try? Self.envelope(at: fileURL))?.clearGeneration ?? 0) + 1
            // Advanced before the removal, so what survives a failed removal is no longer read.
            try writeMarker(generation, of: fileURL)
            do {
                try FileManager.default.removeItem(at: fileURL)
            } catch CocoaError.fileNoSuchFile {
                // Nothing was recorded yet.
            }
            // Keeps the count should the marker be lost.
            try write(Envelope(clearGeneration: generation, entries: []), to: fileURL)
        }
    }

    /// Returns without writing anything; safe to call on an event loop. Only the small clear marker is read here, or the
    /// file while there is none: an event submitted before a `clear` must keep the generation from before it, however late
    /// the queue gets to it. Nothing is recorded while the marker is damaged.
    func record(_ subject: PluginDiagnosticSubject, _ outcome: PluginExecutionOutcome, at date: Date = .now) {
        let subject = PluginDiagnosticSubject(
            host: String(subject.host.prefix(253)),
            pluginID: subject.pluginID.map(Self.key(forRevision:)),
        )
        guard let fileURL, let generation = try? readGeneration(of: fileURL) else { return }
        queue.async { [self] in
            let entry = PluginDiagnosticEntry(
                host: subject.host, pluginID: subject.pluginID,
                counts: [outcome.rawValue: 1], lastAt: date, lastOutcome: outcome,
            )
            if let buffered = pending[subject], buffered.generation >= generation {
                // One from before a clear that arrives after a later one is already erased.
                if buffered.generation == generation { pending[subject]?.entry.merge(entry) }
            } else {
                if pending[subject] == nil, pending.count >= Self.maxEntries,
                   let oldest = pending.min(by: { $0.value.entry.lastAt < $1.value.entry.lastAt })
                {
                    pending[oldest.key] = nil
                }
                pending[subject] = Buffered(generation: generation, entry: entry)
            }
            guard !isFlushScheduled else { return }
            isFlushScheduled = true
            queue.asyncAfter(deadline: .now() + flushDelay) { [self] in write() }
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

    /// Newest first. Empty when the files cannot be read, which includes a damaged clear marker and a wait for the lock that
    /// was given up on.
    func entries(shouldCancel: (() -> Bool)? = nil) -> [PluginDiagnosticEntry] {
        (try? loadEntries(shouldCancel: shouldCancel)) ?? []
    }

    /// `entries`, but throws `CancellationError` rather than report nothing once the calling task is cancelled or
    /// `shouldCancel` returns `true` while the lock is wanted, and throws while the clear marker is damaged or cannot be
    /// read. Outcomes still buffered then stay so.
    func loadEntries(shouldCancel: (() -> Bool)? = nil) throws -> [PluginDiagnosticEntry] {
        // Asked of the calling task by name: the block on `queue` is not promised to run as part of it.
        try withUnsafeCurrentTask { task in
            let isCancelled = { shouldCancel?() == true || task?.isCancelled == true }
            return try queue.sync {
                write(shouldCancel: isCancelled)
                guard let fileURL else { return [] }
                do {
                    return try locked(fileURL, timeout: lockTimeout, shouldCancel: isCancelled) {
                        try stored(at: fileURL, in: readGeneration(of: fileURL))
                    }
                } catch SharedStoreLockError.cancelled {
                    throw CancellationError()
                } catch is SharedStoreLockError {
                    return []
                }
            }
        }
    }

    /// Only the entries published in `generation`. Needs the lock.
    private func stored(at fileURL: URL, in generation: Int) -> [PluginDiagnosticEntry] {
        guard let envelope = try? Self.envelope(at: fileURL), envelope.clearGeneration == generation else { return [] }
        return envelope.entries
    }

    /// `nil` when there is no file, or nothing in it worth keeping. Throws when it cannot be read.
    private static func envelope(at fileURL: URL) throws -> Envelope? {
        do {
            guard let size = try fileURL.resourceValues(forKeys: [.fileSizeKey]).fileSize, size <= maxFileBytes else { return nil }
            return try decodeEnvelope(Data(contentsOf: fileURL))
        } catch CocoaError.fileReadNoSuchFile {
            return nil
        }
    }

    /// Files of earlier versions are a bare list of entries, which counts as generation 0.
    private static func decodeEnvelope(_ data: Data) -> Envelope? {
        let decoder = JSONDecoder()
        if let envelope = try? decoder.decode(Envelope.self, from: data) { return envelope }
        guard let entries = try? decoder.decode([PluginDiagnosticEntry].self, from: data) else { return nil }
        return Envelope(clearGeneration: 0, entries: entries)
    }

    private static func markerURL(of fileURL: URL) -> URL {
        fileURL.appendingPathExtension("cleared")
    }

    /// Never removed: a new file would not exclude the holders of the old one.
    private static func lockURL(of fileURL: URL) -> URL {
        fileURL.appendingPathExtension("lock")
    }

    var lockURL: URL? {
        fileURL.map(Self.lockURL(of:))
    }

    /// Runs `body` while no other store, in this process or another, changes the files. Not re-entrant.
    private func locked<T>(
        _ fileURL: URL, timeout: TimeInterval, shouldCancel: (() -> Bool)? = nil, _ body: () throws -> T,
    ) throws -> T {
        let lockURL = Self.lockURL(of: fileURL)
        try FileManager.default.createDirectory(at: lockURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        return try SharedStoreLock.withLock(lockURL: lockURL, timeout: timeout, shouldCancel: shouldCancel, body)
    }

    private func write(shouldCancel: (() -> Bool)? = nil) {
        isFlushScheduled = false
        guard !pending.isEmpty else { return }
        guard isRecordingAllowed() else {
            pending = [:]
            return
        }
        // What cannot be locked or checked stays buffered for the next flush.
        guard let fileURL else { return }
        try? locked(fileURL, timeout: lockTimeout, shouldCancel: shouldCancel) { try publish(to: fileURL) }
    }

    /// Merges the buffered outcomes into the file. Needs the lock.
    private func publish(to fileURL: URL) throws {
        let generation = try readGeneration(of: fileURL)
        // Put back while it is missing, so that `record` need not read the whole file.
        if try markedGeneration(of: fileURL) == nil { try writeMarker(generation, of: fileURL) }
        let current = pending.values.filter { $0.generation == generation }.map(\.entry)
        pending = [:]
        guard !current.isEmpty else { return }
        var merged = Dictionary(stored(at: fileURL, in: generation).map { ($0.subject, $0) }) { first, _ in first }
        for entry in current {
            let subject = entry.subject
            if merged[subject] != nil {
                merged[subject]?.merge(entry)
            } else {
                merged[subject] = entry
            }
        }
        let newest = Array(merged.values.sorted { $0.lastAt > $1.lastAt }.prefix(Self.maxEntries))
        try write(Envelope(clearGeneration: generation, entries: newest), to: fileURL)
    }
}

private extension PluginExecutionDiagnosticsStore {
    /// Advanced by every `clear`, in whichever process ran it. Throws while the marker is damaged or cannot be read. While
    /// there is no marker it is the count the file was published with, so a lost one brings nothing back.
    func readGeneration(of fileURL: URL) throws -> Int {
        try markedGeneration(of: fileURL) ?? max(0, Self.envelope(at: fileURL)?.clearGeneration ?? 0)
    }

    /// `nil` only when there is no marker file. A damaged one is not a count of 0: that would bring back what was erased.
    func markedGeneration(of fileURL: URL) throws -> Int? {
        let data: Data
        do {
            data = try Data(contentsOf: Self.markerURL(of: fileURL))
        } catch CocoaError.fileReadNoSuchFile {
            return nil
        }
        return try JSONDecoder().decode(ClearMarker.self, from: data).clearGeneration
    }

    /// Needs the lock. An atomic replacement keeps the permissions of the old file, so they are set on both sides of it.
    func writeMarker(_ generation: Int, of fileURL: URL) throws {
        let markerURL = Self.markerURL(of: fileURL)
        chmod(markerURL.path, 0o600)
        try write(ClearMarker(clearGeneration: generation), to: markerURL)
        chmod(markerURL.path, 0o600)
    }

    func write(_ value: some Encodable, to url: URL) throws {
        try JSONEncoder().encode(value).write(to: url, options: writingOptions)
    }

    var writingOptions: Data.WritingOptions {
        var options: Data.WritingOptions = [.atomic]
        #if os(iOS)
        options.insert(.completeFileProtectionUntilFirstUserAuthentication)
        #endif
        return options
    }
}
