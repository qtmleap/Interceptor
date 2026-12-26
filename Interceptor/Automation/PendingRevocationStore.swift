import Foundation

enum PendingRevocationStoreError: Error, Equatable {
    /// The list cannot be located, so it is neither empty nor written.
    case sharedContainerUnavailable
}

/// Plugin revisions whose revocation could not be written. The app records them; the tunnel and Auto Connect treat
/// every listed revision as revoked until reconciliation removes it.
struct PendingRevocationStore: Sendable {
    /// Set when the list itself could not be written. The list is then not trustworthy, so everything is blocked.
    static let writeFailedKey = "pendingRevocationWriteFailed"
    private static let recordStampKey = "pendingRevocationRecordStamp"
    private static let grantStampKey = "pendingRevocationGrantStamp"

    /// `nil` without an App Group container, where nothing can be read or written. Asked on every use, because the
    /// container can become reachable after launch.
    var fileURL: URL? {
        resolveFileURL()
    }

    private let resolveFileURL: @Sendable () -> URL?
    /// App Group defaults, so the tunnel sees the flag. `UserDefaults` is thread-safe but not annotated `Sendable`.
    private nonisolated(unsafe) let defaults: UserDefaults

    init(fileURL: URL, defaults: UserDefaults = UserDefaults(suiteName: AutomationSharedConfiguration.appGroup) ?? .standard) {
        self.init(resolvingFileURL: { fileURL }, defaults: defaults)
    }

    init(
        resolvingFileURL: @escaping @Sendable () -> URL?,
        defaults: UserDefaults = UserDefaults(suiteName: AutomationSharedConfiguration.appGroup) ?? .standard,
    ) {
        resolveFileURL = resolvingFileURL
        self.defaults = defaults
    }

    var hasWriteFailure: Bool {
        defaults.bool(forKey: Self.writeFailedKey)
    }

    /// Only for a caller that has settled every revocation and persisted the result.
    func clearWriteFailure() {
        defaults.removeObject(forKey: Self.writeFailedKey)
    }

    /// Changes whenever a revocation is recorded or carried out, or a write fails, and stays changed once that is
    /// settled. Compared across a suspension to notice one that came and went. Reads no file, so the tunnel can also
    /// compare it on an event loop.
    var recordStamp: String? {
        defaults.string(forKey: Self.recordStampKey)
    }

    private func noteRecord() {
        defaults.set(UUID().uuidString, forKey: Self.recordStampKey)
    }

    /// What a send permit compares across its suspensions: changes with `recordStamp`, and with every publication of
    /// grants. Reads no file.
    var permitStamp: String {
        "\(recordStamp ?? "")/\(defaults.string(forKey: Self.grantStampKey) ?? "")"
    }

    /// Called right before and right after grants are published, which closes the permits taken until then. Separate from
    /// `recordStamp`, as nothing is revoked: Auto Connect is not called off and no revision is listed.
    func noteGrantPublication() {
        defaults.set(UUID().uuidString, forKey: Self.grantStampKey)
    }

    static var shared: PendingRevocationStore {
        PendingRevocationStore(resolvingFileURL: {
            AutomationSharedConfiguration.activationURL()?.deletingLastPathComponent().appending(path: "pending-revocations.json")
        })
    }

    /// Fails closed: an unreadable or unreachable list is not an empty one.
    var hasPending: Bool {
        hasWriteFailure || (try? load())?.isEmpty != true
    }

    /// Fails closed, like `hasPending`.
    func blocks(_ id: String) -> Bool {
        hasWriteFailure || (try? load())?.contains(id) != false
    }

    /// Empty only when the container is there and holds no list. Throws when the container is unavailable, or the file
    /// cannot be read or decoded.
    func load() throws -> Set<String> {
        try load(from: fileURL)
    }

    private func load(from fileURL: URL?) throws -> Set<String> {
        guard let fileURL else { throw PendingRevocationStoreError.sharedContainerUnavailable }
        do {
            return try JSONDecoder().decode(Set<String>.self, from: Data(contentsOf: fileURL))
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return []
        }
    }

    func insert(_ id: String) throws {
        noteRecord()
        try flaggingFailure {
            // Read and written at one location, so a list that just became reachable is never overwritten unread.
            let url = fileURL
            var ids = try load(from: url)
            guard ids.insert(id).inserted else { return }
            try write(ids, to: url)
            // Again, for whoever took the stamp before the list could be read.
            noteRecord()
        }
    }

    /// Also called for a revocation that succeeded at once, which is how the tunnel hears of it before reading the grants.
    func remove(_ id: String) throws {
        noteRecord()
        try flaggingFailure {
            // Read and written at one location, so a list that just became reachable is never overwritten unread.
            let url = fileURL
            var ids = try load(from: url)
            guard ids.remove(id) != nil else { return }
            try write(ids, to: url)
        }
    }

    func replace(_ ids: Set<String>) throws {
        if !ids.isEmpty { noteRecord() }
        try flaggingFailure { try write(ids, to: fileURL) }
        if !ids.isEmpty { noteRecord() }
    }

    private func flaggingFailure(_ operation: () throws -> Void) throws {
        do {
            try operation()
        } catch {
            defaults.set(true, forKey: Self.writeFailedKey)
            noteRecord()
            throw error
        }
    }

    /// Atomic, so the tunnel never reads a partial list.
    private func write(_ ids: Set<String>, to fileURL: URL?) throws {
        guard let fileURL else { throw PendingRevocationStoreError.sharedContainerUnavailable }
        try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        var options: Data.WritingOptions = [.atomic]
        #if os(iOS)
        options.insert(.completeFileProtectionUntilFirstUserAuthentication)
        #endif
        try JSONEncoder().encode(ids.sorted()).write(to: fileURL, options: options)
    }
}
