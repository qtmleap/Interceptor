import Foundation
import SwiftyLogger

/// The token deletions that have to outlive the process, in a file of their own: an atomic write of a file says when it
/// failed, which a write of `UserDefaults` does not. One write moves a host from being deleted to deleted.
struct TokenDeletionJournal: Sendable {
    struct Entries: Codable {
        /// Listed before the token goes, and until that it is gone is written.
        var pending: Set<String> = []
        var deleted: [String: Date] = [:]
    }

    static let shared = TokenDeletionJournal(url: .applicationSupportDirectory.appending(path: "token-deletions.plist"))

    let url: URL
    /// Tests replace it to fail a write.
    var write: @Sendable (Data, URL) throws -> Void = { data, url in
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }

    /// One that is there but cannot be read counts every token host as being deleted, so that none is restored before the
    /// Keychain was asked.
    var entries: Entries {
        do {
            return try PropertyListDecoder().decode(Entries.self, from: Data(contentsOf: url))
        } catch CocoaError.fileReadNoSuchFile {
            return Entries()
        } catch {
            SwiftyLogger.error("Failed to read the token deletions: \(error)")
            return Entries(pending: Set(Tuberose.tokenHosts))
        }
    }

    /// Only for the operations of `TokenKeychainWorker`, so that no write is lost to another.
    func update(_ change: (inout Entries) -> Void) throws {
        var entries = entries
        change(&entries)
        try write(PropertyListEncoder().encode(entries), url)
    }
}
