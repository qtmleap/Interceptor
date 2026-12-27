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

    /// What one read of the journal found.
    enum LoadResult: Sendable {
        /// Empty when there is no file yet.
        case loaded(Entries)
        /// Read, but no journal can be made of it.
        case damaged
        /// Not read, so nothing is known of it, and it may well be sound.
        case unavailable(any Error)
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

    /// Reading the file and decoding it fail apart. What a decoder throws for a damaged file is not only `DecodingError`,
    /// so any error of it means that the file is damaged.
    func load() -> LoadResult {
        let data: Data
        do {
            data = try read(url)
        } catch CocoaError.fileReadNoSuchFile {
            return .loaded(Entries())
        } catch {
            SwiftyLogger.error("Failed to read the token deletions: \(error)")
            return .unavailable(error)
        }
        do {
            return try .loaded(PropertyListDecoder().decode(Entries.self, from: data))
        } catch {
            SwiftyLogger.error("The token deletions are damaged: \(error)")
            return .damaged
        }
    }

    /// Only for the operations of `TokenKeychainWorker`, so that no write is lost to another. A damaged file is started
    /// over; one that only could not be read now is left as it is, and this throws. Returns what was written.
    @discardableResult
    func update(_ change: (inout Entries) -> Void) throws -> Entries {
        var entries: Entries
        switch load() {
            case let .loaded(found): entries = found
            case .damaged: entries = .damaged
            case let .unavailable(error): throw error
        }
        change(&entries)
        try write(PropertyListEncoder().encode(entries), url)
        return entries
    }
}

extension TokenDeletionJournal.Entries {
    /// What stands for a damaged file: every token host counts as being deleted, so that none is restored before the
    /// Keychain was asked.
    static var damaged: Self {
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
