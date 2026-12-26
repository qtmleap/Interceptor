import Foundation
import Mudmouth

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

        /// The next clear. The count starts over instead of overflowing: only the epoch has to be new.
        static func after(_ clearGeneration: Int) -> Self {
            let next = clearGeneration >= .max ? 1 : max(0, clearGeneration) + 1
            return Self(clearGeneration: next, clearEpoch: UUID().uuidString)
        }
    }

    /// The published file. Entries of another clear than the latest one were written before it.
    struct Envelope: Codable {
        let clearGeneration: Int
        let clearEpoch: String?
        let entries: [PluginDiagnosticEntry]

        init(clear: ClearMarker, entries: [PluginDiagnosticEntry]) {
            clearGeneration = clear.clearGeneration
            clearEpoch = clear.clearEpoch
            self.entries = entries
        }

        var clear: ClearMarker {
            ClearMarker(clearGeneration: clearGeneration, clearEpoch: clearEpoch)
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

    /// What `record` stamps an outcome with: a clear that has an epoch, or `nil` to drop the outcome. It runs on an event
    /// loop, so only the marker is read once it has one. Until then one is established, without waiting for the lock.
    func recordingClear(of fileURL: URL) throws -> ClearMarker? {
        let marker = try marker(of: fileURL)
        if let marker, marker.clearEpoch != nil { return marker }
        // Nothing is written while recording is not allowed.
        guard isRecordingAllowed() else { return nil }
        try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        if marker == nil, !FileManager.default.fileExists(atPath: fileURL.path) {
            let first = ClearMarker(clearGeneration: 0, clearEpoch: UUID().uuidString)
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
        let clear = ClearMarker(clearGeneration: found.clear.clearGeneration, clearEpoch: UUID().uuidString)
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
    }
}

extension PluginExecutionDiagnosticsStore.Envelope {
    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        clearGeneration = try max(0, container.decode(Int.self, forKey: .clearGeneration))
        clearEpoch = try container.decodeIfPresent(String.self, forKey: .clearEpoch)
        entries = try container.decode([PluginDiagnosticEntry].self, forKey: .entries)
    }
}
