import Foundation

/// Plugin revisions whose revocation could not be written. The app records them; the tunnel and Auto Connect treat
/// every listed revision as revoked until reconciliation removes it.
struct PendingRevocationStore: Sendable {
    /// `nil` without an App Group container, where no plugin can run either.
    let fileURL: URL?

    static var shared: PendingRevocationStore {
        let directory = AutomationSharedConfiguration.activationURL()?.deletingLastPathComponent()
        return PendingRevocationStore(fileURL: directory?.appending(path: "pending-revocations.json"))
    }

    /// Fails closed: an unreadable list is not an empty one.
    var hasPending: Bool {
        (try? load())?.isEmpty != true
    }

    /// Fails closed, like `hasPending`.
    func blocks(_ id: String) -> Bool {
        (try? load())?.contains(id) != false
    }

    /// Throws when the file exists but cannot be read or decoded.
    func load() throws -> Set<String> {
        guard let fileURL else { return [] }
        do {
            return try JSONDecoder().decode(Set<String>.self, from: Data(contentsOf: fileURL))
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return []
        }
    }

    func insert(_ id: String) throws {
        var ids = try load()
        guard ids.insert(id).inserted else { return }
        try replace(ids)
    }

    func remove(_ id: String) throws {
        var ids = try load()
        guard ids.remove(id) != nil else { return }
        try replace(ids)
    }

    /// Atomic, so the tunnel never reads a partial list.
    func replace(_ ids: Set<String>) throws {
        guard let fileURL else { return }
        try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        var options: Data.WritingOptions = [.atomic]
        #if os(iOS)
        options.insert(.completeFileProtectionUntilFirstUserAuthentication)
        #endif
        try JSONEncoder().encode(ids.sorted()).write(to: fileURL, options: options)
    }
}
