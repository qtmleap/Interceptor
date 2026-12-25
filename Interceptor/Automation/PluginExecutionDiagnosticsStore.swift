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

/// Aggregated outcomes shared by the tunnel (writer) and the app (reader). Writes are coalesced off the caller's
/// thread, merged into the file on disk and atomic. Losing diagnostics is acceptable, so failures are ignored.
final class PluginExecutionDiagnosticsStore: @unchecked Sendable {
    static let maxEntries = 64
    private static let maxFileBytes = 256 * 1_024

    static let shared = PluginExecutionDiagnosticsStore(
        fileURL: AutomationSharedConfiguration.activationURL()?.deletingLastPathComponent().appending(path: "plugin-diagnostics.json"),
        isRecordingAllowed: { CaptureAuthorization.isGranted },
    )

    /// Revision IDs embed a source URL and can be long, so a fixed-size digest is stored. Writer and reader share this.
    static func key(forRevision revisionID: String) -> String {
        SHA256.hash(data: Data(revisionID.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    private let fileURL: URL?
    private let flushDelay: TimeInterval
    private let isRecordingAllowed: @Sendable () -> Bool
    private let queue = DispatchQueue(label: "PluginExecutionDiagnosticsStore", qos: .utility)
    // Both are confined to `queue`.
    private var pending: [PluginDiagnosticSubject: PluginDiagnosticEntry] = [:]
    private var isFlushScheduled = false

    init(fileURL: URL?, flushDelay: TimeInterval = 1, isRecordingAllowed: @escaping @Sendable () -> Bool = { true }) {
        self.fileURL = fileURL
        self.flushDelay = flushDelay
        self.isRecordingAllowed = isRecordingAllowed
    }

    /// Erases every outcome. The marker also discards what another process still has buffered from before.
    func clear(at date: Date = .now) {
        queue.sync {
            pending = [:]
            guard let fileURL, let clearedURL else { return }
            try? FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? JSONEncoder().encode(date).write(to: clearedURL, options: writingOptions)
            try? FileManager.default.removeItem(at: fileURL)
        }
    }

    /// Returns immediately; safe to call on an event loop.
    func record(_ subject: PluginDiagnosticSubject, _ outcome: PluginExecutionOutcome, at date: Date = .now) {
        let subject = PluginDiagnosticSubject(
            host: String(subject.host.prefix(253)),
            pluginID: subject.pluginID.map(Self.key(forRevision:)),
        )
        queue.async { [self] in
            let entry = PluginDiagnosticEntry(
                host: subject.host, pluginID: subject.pluginID,
                counts: [outcome.rawValue: 1], lastAt: date, lastOutcome: outcome,
            )
            if pending[subject] != nil {
                pending[subject]?.merge(entry)
            } else {
                if pending.count >= Self.maxEntries, let oldest = pending.min(by: { $0.value.lastAt < $1.value.lastAt }) {
                    pending[oldest.key] = nil
                }
                pending[subject] = entry
            }
            guard !isFlushScheduled else { return }
            isFlushScheduled = true
            queue.asyncAfter(deadline: .now() + flushDelay) { [self] in write() }
        }
    }

    /// Writes anything still buffered before returning.
    func flush() {
        queue.sync { write() }
    }

    /// Newest first.
    func entries() -> [PluginDiagnosticEntry] {
        queue.sync {
            write()
            return stored()
        }
    }

    private func stored() -> [PluginDiagnosticEntry] {
        guard let fileURL,
              let size = try? fileURL.resourceValues(forKeys: [.fileSizeKey]).fileSize, size <= Self.maxFileBytes,
              let data = try? Data(contentsOf: fileURL),
              let entries = try? JSONDecoder().decode([PluginDiagnosticEntry].self, from: data)
        else { return [] }
        return current(entries)
    }

    private var clearedURL: URL? {
        fileURL?.appendingPathExtension("cleared")
    }

    private var writingOptions: Data.WritingOptions {
        var options: Data.WritingOptions = [.atomic]
        #if os(iOS)
        options.insert(.completeFileProtectionUntilFirstUserAuthentication)
        #endif
        return options
    }

    /// Drops whatever predates the last `clear`.
    private func current(_ entries: [PluginDiagnosticEntry]) -> [PluginDiagnosticEntry] {
        guard let clearedURL, let data = try? Data(contentsOf: clearedURL),
              let cleared = try? JSONDecoder().decode(Date.self, from: data) else { return entries }
        return entries.filter { $0.lastAt > cleared }
    }

    private func write() {
        isFlushScheduled = false
        guard let fileURL, !pending.isEmpty else { return }
        guard isRecordingAllowed() else {
            pending = [:]
            return
        }
        var merged = Dictionary(stored().map { ($0.subject, $0) }) { first, _ in first }
        for entry in current(Array(pending.values)) {
            let subject = entry.subject
            if merged[subject] != nil {
                merged[subject]?.merge(entry)
            } else {
                merged[subject] = entry
            }
        }
        pending = [:]
        let newest = Array(merged.values.sorted { $0.lastAt > $1.lastAt }.prefix(Self.maxEntries))
        try? FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? JSONEncoder().encode(newest).write(to: fileURL, options: writingOptions)
    }
}
