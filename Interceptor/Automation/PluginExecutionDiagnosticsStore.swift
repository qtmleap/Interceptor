import CryptoKit
import Foundation
import Mudmouth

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

        /// The backing inside the directory of `activationURL`, which is `nil` without the shared container.
        static func shared(besides activationURL: URL?) -> StorageBacking {
            guard let activationURL else { return .unavailable }
            return .file(activationURL.deletingLastPathComponent().appending(path: "plugin-diagnostics.json"))
        }
    }

    static let shared = PluginExecutionDiagnosticsStore(
        storage: .shared(besides: AutomationSharedConfiguration.activationURL()),
        isRecordingAllowed: { CaptureAuthorization.isGranted },
    )

    /// Revision IDs embed a source URL and can be long, so a fixed-size digest is stored. Writer and reader share this.
    static func key(forRevision revisionID: String) -> String {
        SHA256.hash(data: Data(revisionID.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    private let storage: StorageBacking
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
    init(
        storage: StorageBacking, flushDelay: TimeInterval = 1, isRecordingAllowed: @escaping @Sendable () -> Bool = { true },
        queue: DispatchQueue = DispatchQueue(label: "PluginExecutionDiagnosticsStore", qos: .utility),
        lockTimeout: TimeInterval = defaultLockTimeout,
    ) {
        self.lockTimeout = lockTimeout
        self.queue = queue
        self.storage = storage
        self.flushDelay = flushDelay
        self.isRecordingAllowed = isRecordingAllowed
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
        guard case let .file(url) = storage else { return nil }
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
        let deadline = ProcessInfo.processInfo.systemUptime + timeout
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
            queue.async(qos: .userInitiated, flags: .enforceQoS) { [self] in
                let remaining = max(0, deadline - ProcessInfo.processInfo.systemUptime)
                continuation.resume(with: Result { try erase(lockTimeout: remaining) })
            }
        }
    }

    /// Confined to `queue`.
    private func erase(lockTimeout: TimeInterval) throws {
        pending = [:]
        // Reporting success here would claim a deletion that never happened.
        guard storage != .unavailable else { throw PluginExecutionDiagnosticsError.storageUnavailable }
        guard let fileURL, let markerURL else { return }
        try locked(timeout: lockTimeout) {
            // Advanced before the removal, so what survives a failed removal is no longer read.
            let marker = try ClearMarker(clearGeneration: readGeneration() + 1)
            try JSONEncoder().encode(marker).write(to: markerURL, options: writingOptions)
            do {
                try FileManager.default.removeItem(at: fileURL)
            } catch CocoaError.fileNoSuchFile {
                // Nothing was recorded yet.
            }
        }
    }

    /// Returns without writing anything; safe to call on an event loop. Only the small clear marker is read here:
    /// an event submitted before a `clear` must keep the generation from before it, however late the queue gets to it.
    func record(_ subject: PluginDiagnosticSubject, _ outcome: PluginExecutionOutcome, at date: Date = .now) {
        let subject = PluginDiagnosticSubject(
            host: String(subject.host.prefix(253)),
            pluginID: subject.pluginID.map(Self.key(forRevision:)),
        )
        guard let generation = try? readGeneration() else { return }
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

    /// Newest first.
    func entries() -> [PluginDiagnosticEntry] {
        queue.sync {
            write()
            return (try? locked(timeout: lockTimeout) { try stored(in: readGeneration()) }) ?? []
        }
    }

    /// Only the entries published in `generation`. Needs the lock.
    private func stored(in generation: Int) -> [PluginDiagnosticEntry] {
        guard let fileURL,
              let size = try? fileURL.resourceValues(forKeys: [.fileSizeKey]).fileSize, size <= Self.maxFileBytes,
              let data = try? Data(contentsOf: fileURL),
              let envelope = Self.decodeEnvelope(data), envelope.clearGeneration == generation
        else { return [] }
        return envelope.entries
    }

    /// Files of earlier versions are a bare list of entries, which counts as generation 0.
    private static func decodeEnvelope(_ data: Data) -> Envelope? {
        let decoder = JSONDecoder()
        if let envelope = try? decoder.decode(Envelope.self, from: data) { return envelope }
        guard let entries = try? decoder.decode([PluginDiagnosticEntry].self, from: data) else { return nil }
        return Envelope(clearGeneration: 0, entries: entries)
    }

    private var markerURL: URL? {
        fileURL?.appendingPathExtension("cleared")
    }

    /// Never removed: a new file would not exclude the holders of the old one.
    var lockURL: URL? {
        fileURL?.appendingPathExtension("lock")
    }

    /// Runs `body` while no other store, in this process or another, changes the files. Not re-entrant.
    private func locked<T>(timeout: TimeInterval, _ body: () throws -> T) throws -> T {
        // `nil` would be the lock of the history, so it is not passed on.
        guard let lockURL else { return try body() }
        try FileManager.default.createDirectory(at: lockURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        return try SharedStoreLock.withLock(lockURL: lockURL, timeout: timeout, body)
    }

    /// Advanced by every `clear`, in whichever process ran it. Throws while the marker exists but cannot be read.
    private func readGeneration() throws -> Int {
        guard let markerURL else { return 0 }
        do {
            let data = try Data(contentsOf: markerURL)
            return (try? JSONDecoder().decode(ClearMarker.self, from: data))?.clearGeneration ?? 0
        } catch CocoaError.fileReadNoSuchFile {
            return 0
        }
    }

    private var writingOptions: Data.WritingOptions {
        var options: Data.WritingOptions = [.atomic]
        #if os(iOS)
        options.insert(.completeFileProtectionUntilFirstUserAuthentication)
        #endif
        return options
    }

    private func write() {
        isFlushScheduled = false
        guard !pending.isEmpty else { return }
        guard isRecordingAllowed() else {
            pending = [:]
            return
        }
        // What cannot be locked or checked stays buffered for the next flush.
        try? locked(timeout: lockTimeout) { try publish() }
    }

    /// Merges the buffered outcomes into the file. Needs the lock.
    private func publish() throws {
        guard let fileURL else { return }
        let generation = try readGeneration()
        let current = pending.values.filter { $0.generation == generation }.map(\.entry)
        pending = [:]
        guard !current.isEmpty else { return }
        var merged = Dictionary(stored(in: generation).map { ($0.subject, $0) }) { first, _ in first }
        for entry in current {
            let subject = entry.subject
            if merged[subject] != nil {
                merged[subject]?.merge(entry)
            } else {
                merged[subject] = entry
            }
        }
        let newest = Array(merged.values.sorted { $0.lastAt > $1.lastAt }.prefix(Self.maxEntries))
        let envelope = Envelope(clearGeneration: generation, entries: newest)
        try JSONEncoder().encode(envelope).write(to: fileURL, options: writingOptions)
    }
}
