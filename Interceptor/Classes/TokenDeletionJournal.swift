import Foundation
import SwiftyLogger

/// The token deletions that have to outlive the process, in a file of their own: an atomic write of a file says when it
/// failed, which a write of `UserDefaults` does not. One write moves a host from being deleted to deleted, and what has
/// to agree with that is in the same file.
struct TokenDeletionJournal: Sendable {
    struct Entries: Codable {
        /// Listed before the token goes, and until that it is gone is written.
        var pending: Set<String> = []
        var deleted: [String: Date] = [:]
        /// Per host, advanced by every completed deletion. What `UserDefaults` caches counts only for the one it was
        /// made for, so an older copy of the defaults that survived the process is not taken for the current one.
        var generation: [String: Int] = [:]
        /// Per host, digests of the latest tokens deleted, oldest first.
        var digests: [String: [String]] = [:]
        /// Per host in `pending`, digests of the tokens being removed, written along with the intent. They join `digests`
        /// once the removal is confirmed, and are dropped with an intent whose token turns out to be still stored.
        var provisionalDigests: [String: [String]] = [:]
    }

    static let shared = TokenDeletionJournal(url: .applicationSupportDirectory.appending(path: "token-deletions.plist"))

    let url: URL
    /// Tests replace it to fail a read.
    var read: @Sendable (URL) throws -> Data = { try Data(contentsOf: $0) }
    /// Tests replace it to fail a write.
    var write: @Sendable (Data, URL) throws -> Void = { data, url in
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }

    /// One that is there but cannot be read counts every token host as being deleted, so that none is restored before the
    /// Keychain was asked.
    var entries: Entries {
        do {
            return try load()
        } catch {
            SwiftyLogger.error("Failed to read the token deletions: \(error)")
            return .unreadable
        }
    }

    /// Only for the operations of `TokenKeychainWorker`, so that no write is lost to another. A damaged file is started
    /// over; one that only could not be read now is left as it is, and this throws.
    func update(_ change: (inout Entries) -> Void) throws {
        var entries: Entries
        do {
            entries = try load()
        } catch let error as DecodingError {
            SwiftyLogger.error("Starting the damaged token deletions over: \(error)")
            entries = .unreadable
        }
        change(&entries)
        try write(PropertyListEncoder().encode(entries), url)
    }

    /// Empty when there is no file yet.
    private func load() throws -> Entries {
        do {
            return try PropertyListDecoder().decode(Entries.self, from: read(url))
        } catch CocoaError.fileReadNoSuchFile {
            return Entries()
        }
    }
}

extension TokenDeletionJournal.Entries {
    /// What stands for a file that is there but cannot be read.
    static var unreadable: Self {
        Self(pending: Set(Tuberose.tokenHosts))
    }

    /// A journal written by an earlier version lacks the later keys. A negative generation counts as none.
    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        pending = try container.decode(Set<String>.self, forKey: .pending)
        deleted = try container.decode([String: Date].self, forKey: .deleted)
        generation = try (container.decodeIfPresent([String: Int].self, forKey: .generation) ?? [:]).mapValues { max($0, 0) }
        digests = try container.decodeIfPresent([String: [String]].self, forKey: .digests) ?? [:]
        provisionalDigests = try container.decodeIfPresent([String: [String]].self, forKey: .provisionalDigests) ?? [:]
    }
}
