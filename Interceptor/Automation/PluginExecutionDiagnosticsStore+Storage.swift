import Foundation

/// The published file and the clear marker beside it.
extension PluginExecutionDiagnosticsStore {
    private static let maxFileBytes = 256 * 1_024

    struct ClearMarker: Codable {
        let clearGeneration: Int
    }

    /// The published file. Entries of an older generation than the marker's were written before a clear.
    struct Envelope: Codable {
        let clearGeneration: Int
        let entries: [PluginDiagnosticEntry]
    }

    /// What the two files amount to together.
    struct Published {
        /// `nil` when there is no marker file.
        let markedGeneration: Int?
        /// The higher count of both files, so a marker that is lost or behind the file brings nothing back.
        let generation: Int
        let entries: [PluginDiagnosticEntry]
    }

    /// Needs the lock. Throws while the marker is damaged or cannot be read. A file that cannot be read throws only while
    /// there is no marker to count with.
    func published(at fileURL: URL) throws -> Published {
        let marked = try markedGeneration(of: fileURL)
        let envelope: Envelope?
        do {
            envelope = try Self.envelope(at: fileURL)
        } catch {
            guard marked != nil else { throw error }
            envelope = nil
        }
        let generation = max(0, marked ?? 0, envelope?.clearGeneration ?? 0)
        let entries = envelope?.clearGeneration == generation ? envelope?.entries : nil
        return Published(markedGeneration: marked, generation: generation, entries: entries ?? [])
    }

    /// What `record` stamps an outcome with. It runs on an event loop, so the file is read only while there is no marker.
    /// A marker that is behind the file is repaired by the next publication; until then that stamps outcomes as erased.
    func recordingGeneration(of fileURL: URL) throws -> Int {
        try markedGeneration(of: fileURL) ?? max(0, Self.envelope(at: fileURL)?.clearGeneration ?? 0)
    }

    /// `nil` when there is no file, or nothing in it worth keeping. Throws when it cannot be read.
    static func envelope(at fileURL: URL) throws -> Envelope? {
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

    static func markerURL(of fileURL: URL) -> URL {
        fileURL.appendingPathExtension("cleared")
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

    private var writingOptions: Data.WritingOptions {
        var options: Data.WritingOptions = [.atomic]
        #if os(iOS)
        options.insert(.completeFileProtectionUntilFirstUserAuthentication)
        #endif
        return options
    }
}
