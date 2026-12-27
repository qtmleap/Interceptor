import Darwin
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
    /// The published file is there, but holds nothing that can be read.
    case damagedFile

    var errorDescription: String? {
        switch self {
            case .storageUnavailable: String(localized: "PLUGIN_DIAGNOSTICS_STORAGE_UNAVAILABLE")
            case .damagedFile: String(localized: "PLUGIN_DIAGNOSTICS_DAMAGED")
        }
    }
}

/// The published file and the clear marker beside it.
extension PluginExecutionDiagnosticsStore {
    private static let maxFileBytes = 256 * 1_024

    /// Identifies the latest clear. The content of the marker file.
    struct ClearMarker: Codable, Hashable {
        /// How many clears there were. Starts over when both files are damaged, so it does not identify a clear by itself.
        let clearGeneration: Int
        /// A random value that no other clear has. `nil` only on disk, before one was established or from earlier versions;
        /// an outcome is never buffered under `nil`, which the files being lost would bring back.
        let clearEpoch: String?
        /// When the epoch was started by a clear or established, see `Arrival.now()`. `nil` only on disk, from earlier
        /// versions. Not part of its identity.
        var startedAt: UInt64?

        static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.clearGeneration == rhs.clearGeneration && lhs.clearEpoch == rhs.clearEpoch
        }

        func hash(into hasher: inout Hasher) {
            hasher.combine(clearGeneration)
            hasher.combine(clearEpoch)
        }

        /// The next clear. The count starts over instead of overflowing: only the epoch has to be new.
        static func after(_ clearGeneration: Int) -> Self {
            let next = clearGeneration >= .max ? 1 : max(0, clearGeneration) + 1
            return starting(next)
        }

        /// A new epoch, which starts now: taken when it is made, so that nothing that arrived before counts as later.
        static func starting(_ clearGeneration: Int) -> Self {
            Self(clearGeneration: clearGeneration, clearEpoch: UUID().uuidString, startedAt: Arrival.now())
        }
    }

    /// What `record` knows of an outcome without reading a file.
    struct Arrival: Sendable {
        /// The latest clear seen by then, which another process may have followed with one of its own.
        let clear: ClearMarker?
        let arrivedAt: UInt64

        /// Nanoseconds of a clock that is the same for all processes, runs while the device sleeps and cannot be set.
        /// It starts again with the device.
        static func now() -> UInt64 {
            clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW)
        }

        /// Whether nothing was cleared between the arrival and now, when `current` is the latest clear. Either the same
        /// clear was seen already, or the outcome arrived after `current` had started, a shared tick not counting. Where
        /// no start is known, that cannot be told of an outcome that saw no clear or another one, and it is dropped: the
        /// files may have been lost since.
        func belongs(to current: ClearMarker) -> Bool {
            if let clear, clear == current { return true }
            guard let startedAt = current.startedAt else { return false }
            return arrivedAt > startedAt
        }
    }

    /// The published file. Entries of another clear than the latest one were written before it.
    struct Envelope: Codable {
        let clearGeneration: Int
        let clearEpoch: String?
        /// Kept here as well, should the marker be lost.
        let clearStartedAt: UInt64?
        let entries: [PluginDiagnosticEntry]

        init(clear: ClearMarker, entries: [PluginDiagnosticEntry]) {
            clearGeneration = clear.clearGeneration
            clearEpoch = clear.clearEpoch
            clearStartedAt = clear.startedAt
            self.entries = entries
        }

        var clear: ClearMarker {
            ClearMarker(clearGeneration: clearGeneration, clearEpoch: clearEpoch, startedAt: clearStartedAt)
        }
    }

    /// What the two files amount to together.
    struct Published {
        /// `nil` when there is no marker file.
        let marker: ClearMarker?
        let clear: ClearMarker
        let entries: [PluginDiagnosticEntry]
    }

    /// Never removed: a new file would not exclude the holders of the old one.
    static func lockURL(of fileURL: URL) -> URL {
        fileURL.appendingPathExtension("lock")
    }

    /// Runs `body` while no other store, in this process or another, changes the files. Not re-entrant.
    func locked<T>(
        _ fileURL: URL, timeout: TimeInterval, shouldCancel: (() -> Bool)? = nil, _ body: () throws -> T,
    ) throws -> T {
        let lockURL = Self.lockURL(of: fileURL)
        try FileManager.default.createDirectory(at: lockURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        return try SharedStoreLock.withLock(lockURL: lockURL, timeout: timeout, shouldCancel: shouldCancel, body)
    }

    /// Needs the lock. Throws while the marker is damaged, or either file cannot be read, so that a publication never
    /// replaces outcomes it could not read. A missing or damaged file holds none.
    func published(at fileURL: URL) throws -> Published {
        let marker = try marker(of: fileURL)
        let envelope = try Self.envelope(at: fileURL)
        let clear = Self.latestClear(marker: marker, file: envelope?.clear)
        // Lost files leave nothing for the cached clear to be compared with: `record` starts over, as when new.
        if clear.clearEpoch == nil { knownClear.withLock { $0 = nil } }
        let entries = envelope?.clear == clear ? envelope?.entries : nil
        return Published(marker: marker, clear: clear, entries: entries ?? [])
    }

    /// The marker is written first by a clear, so it wins. Without one, or with one of an earlier version that is behind
    /// the file, only the file knows the latest clear.
    private static func latestClear(marker: ClearMarker?, file: ClearMarker?) -> ClearMarker {
        guard let marker else { return file ?? ClearMarker(clearGeneration: 0, clearEpoch: nil) }
        if let file, marker.clearEpoch == nil, marker.clearGeneration <= file.clearGeneration { return file }
        return marker
    }

    /// What an outcome is stamped with: a clear that has an epoch, or `nil` to drop the outcome. It reads files, so only
    /// the queue of the store asks. Only the marker is read once it has an epoch; until then one is established, without
    /// waiting for the lock.
    func recordingClear(of fileURL: URL) throws -> ClearMarker? {
        let marker = try marker(of: fileURL)
        if let marker, marker.clearEpoch != nil { return marker }
        // Nothing is written while recording is not allowed.
        guard isRecordingAllowed() else { return nil }
        try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        if marker == nil, !FileManager.default.fileExists(atPath: fileURL.path) {
            let first = ClearMarker.starting(0)
            if try createMarker(first, of: fileURL) { return first }
        }
        return try locked(fileURL, timeout: 0) { try establishEpoch(of: fileURL).clear }
    }

    /// `published(at:)`, giving the latest clear an epoch if it has none, as after an earlier version or once both files
    /// are lost. Needs the lock. What an earlier version wrote is carried over, ahead of the marker so that a failure in
    /// between loses nothing.
    func establishEpoch(of fileURL: URL) throws -> Published {
        let found = try published(at: fileURL)
        guard found.clear.clearEpoch == nil else { return found }
        let clear = ClearMarker.starting(found.clear.clearGeneration)
        if !found.entries.isEmpty { try write(Envelope(clear: clear, entries: found.entries), to: fileURL) }
        if found.marker != nil {
            try writeMarker(clear, of: fileURL)
        } else if try !createMarker(clear, of: fileURL) {
            // The `record` of another process created one first, which there is only while there is no file.
            return try published(at: fileURL)
        }
        return Published(marker: clear, clear: clear, entries: found.entries)
    }

    /// Writes the marker unless there is one, whole or not at all. Returns whether it did.
    private func createMarker(_ marker: ClearMarker, of fileURL: URL) throws -> Bool {
        let markerURL = Self.markerURL(of: fileURL)
        let temporaryURL = markerURL.appendingPathExtension(UUID().uuidString)
        // Gone already after a successful rename.
        defer { try? FileManager.default.removeItem(at: temporaryURL) }
        try write(marker, to: temporaryURL)
        chmod(temporaryURL.path, 0o600)
        if renamex_np(temporaryURL.path, markerURL.path, UInt32(RENAME_EXCL)) == 0 { return true }
        let code = errno
        guard code == EEXIST else { throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO) }
        return false
    }

    /// `nil` when there is no file, or nothing in it worth keeping. Throws when it cannot be read.
    static func envelope(at fileURL: URL) throws -> Envelope? {
        do {
            return try intactEnvelope(at: fileURL)
        } catch PluginExecutionDiagnosticsError.damagedFile {
            return nil
        }
    }

    /// `nil` only when there is no file.
    static func intactEnvelope(at fileURL: URL) throws -> Envelope? {
        do {
            guard let size = try fileURL.resourceValues(forKeys: [.fileSizeKey]).fileSize, size <= maxFileBytes,
                  let envelope = try decodeEnvelope(Data(contentsOf: fileURL))
            else { throw PluginExecutionDiagnosticsError.damagedFile }
            return envelope
        } catch CocoaError.fileReadNoSuchFile {
            return nil
        }
    }

    /// Files of earlier versions are a bare list of entries, which counts as generation 0.
    private static func decodeEnvelope(_ data: Data) -> Envelope? {
        let decoder = JSONDecoder()
        if let envelope = try? decoder.decode(Envelope.self, from: data) { return envelope }
        guard let entries = try? decoder.decode([PluginDiagnosticEntry].self, from: data) else { return nil }
        return Envelope(clear: ClearMarker(clearGeneration: 0, clearEpoch: nil), entries: entries)
    }

    static func markerURL(of fileURL: URL) -> URL {
        fileURL.appendingPathExtension("cleared")
    }

    /// `nil` only when there is no marker file. A damaged one is not the state before any clear: that would bring back
    /// what was erased.
    func marker(of fileURL: URL) throws -> ClearMarker? {
        let data: Data
        do {
            data = try Data(contentsOf: Self.markerURL(of: fileURL))
        } catch CocoaError.fileReadNoSuchFile {
            return nil
        }
        return try JSONDecoder().decode(ClearMarker.self, from: data)
    }

    /// Needs the lock. An atomic replacement keeps the permissions of the old file, so they are set on both sides of it.
    func writeMarker(_ marker: ClearMarker, of fileURL: URL) throws {
        let markerURL = Self.markerURL(of: fileURL)
        chmod(markerURL.path, 0o600)
        try write(marker, to: markerURL)
        chmod(markerURL.path, 0o600)
    }

    func write(_ value: some Encodable, to url: URL) throws {
        try JSONEncoder().encode(value).write(to: url, options: writingOptions)
    }

    private var writingOptions: Data.WritingOptions {
        var options: Data.WritingOptions = [.atomic]
        #if os(iOS)
        options.insert(.completeFileProtectionUntilFirstUserAuthentication)
        #endif
        return options
    }
}

/// A count that cannot be right is read as none, by both files alike.
extension PluginExecutionDiagnosticsStore.ClearMarker {
    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        clearGeneration = try max(0, container.decode(Int.self, forKey: .clearGeneration))
        clearEpoch = try container.decodeIfPresent(String.self, forKey: .clearEpoch)
        startedAt = try container.decodeIfPresent(UInt64.self, forKey: .startedAt)
    }
}

extension PluginExecutionDiagnosticsStore.Envelope {
    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        clearGeneration = try max(0, container.decode(Int.self, forKey: .clearGeneration))
        clearEpoch = try container.decodeIfPresent(String.self, forKey: .clearEpoch)
        clearStartedAt = try container.decodeIfPresent(UInt64.self, forKey: .clearStartedAt)
        entries = try container.decode([PluginDiagnosticEntry].self, forKey: .entries)
    }
}
