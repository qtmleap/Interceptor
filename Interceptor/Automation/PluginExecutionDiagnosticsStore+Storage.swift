import Foundation

/// The published file and the clear marker beside it.
extension PluginExecutionDiagnosticsStore {
    private static let maxFileBytes = 256 * 1_024

    /// Identifies the latest clear. The content of the marker file.
    struct ClearMarker: Codable, Hashable {
        /// How many clears there were. Starts over when both files are damaged, so it does not identify a clear by itself.
        let clearGeneration: Int
        /// A random value that no other clear has. `nil` when there was none yet, or only ones of earlier versions.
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

    /// Needs the lock. Throws while the marker is damaged or cannot be read. A file that cannot be read throws only while
    /// there is no marker to tell the latest clear.
    func published(at fileURL: URL) throws -> Published {
        let marker = try marker(of: fileURL)
        let envelope: Envelope?
        do {
            envelope = try Self.envelope(at: fileURL)
        } catch {
            guard marker != nil else { throw error }
            envelope = nil
        }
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

    /// What `record` stamps an outcome with. It runs on an event loop, so the file is read only while there is no marker.
    /// A marker that is behind the file is repaired by the next publication; until then that stamps outcomes as erased.
    func recordingClear(of fileURL: URL) throws -> ClearMarker {
        if let marker = try marker(of: fileURL) { return marker }
        return try Self.latestClear(marker: nil, file: Self.envelope(at: fileURL)?.clear)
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
