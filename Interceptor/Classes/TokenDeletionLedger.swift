import Foundation
import SwiftyLogger

/// A deletion that could not first be written down, so the token was left where it was.
struct TokenDeletionNotRecorded: LocalizedError {
    var errorDescription: String? {
        String(localized: "TOKEN_DELETION_NOT_RECORDED")
    }
}

/// What is remembered about deleted tokens, so that they do not come back. It is read anywhere, and written only by the
/// operations of `TokenKeychainWorker`, so that no write is lost to another.
struct TokenDeletionLedger: @unchecked Sendable {
    private static let deletionDatesKey = "TokenDeletionDates"
    private static let excludedRecordIDsKey = "ExcludedTokenRecordIDs"
    /// Per host, the journal's generation that the list under `excludedRecordIDsKey` was made for.
    private static let excludedGenerationsKey = "ExcludedTokenRecordGenerations"
    private static let deletedDigestsKey = "DeletedTokenDigests"
    static let maxDigestsPerHost = 20

    /// The consent defaults; `UserDefaults` is thread safe.
    let defaults: UserDefaults
    /// What must not be lost; its writes say when they failed.
    let journal: TokenDeletionJournal

    /// When each host's token was last deleted. Synced copies must not restore it.
    var deletionDates: [String: Date] {
        let noted = defaults.dictionary(forKey: Self.deletionDatesKey) as? [String: Date] ?? [:]
        return noted.merging(journal.entries.deleted) { max($0, $1) }
    }

    /// Hosts whose token is being removed from this device. Listed before it goes, so that an app stopped before the date
    /// is written does not take a synced copy for one of a host never deleted.
    var pendingDeletions: Set<String> {
        journal.entries.pending
    }

    /// The hosts no synced copy may be shown or copied for.
    var deletedHosts: Set<String> {
        Set(deletionDates.keys).union(pendingDeletions)
    }

    /// Lists `host` as being deleted and remembers `tokens` as deleted, in one write ahead of the Keychain. Throws when
    /// that is not written, so that nothing is removed without it.
    func recordIntent(_ host: String, of tokens: [AccessToken] = []) throws {
        let digests = Set(tokens.map { TokenRecordScanner.digest(of: $0) })
        do {
            try journal.update {
                $0.pending.insert(host)
                guard !digests.isEmpty else { return }
                let kept = ($0.digests[host] ?? []).filter { !digests.contains($0) }
                $0.digests[host] = Array((kept + digests).suffix(Self.maxDigestsPerHost))
            }
        } catch {
            SwiftyLogger.error("Failed to record the deletion of the token of \(host): \(error)")
            throw TokenDeletionNotRecorded()
        }
    }

    /// The token of `host` is still stored. Should this not be written, the next settlement finds that out again.
    func withdrawIntent(_ host: String) {
        do {
            try journal.update { $0.pending.remove(host) }
        } catch {
            SwiftyLogger.error("Failed to withdraw the deletion of the token of \(host): \(error)")
        }
    }

    /// The removal that `recordIntent` announced failed, so its token is not a deleted one: the digests of `host` are
    /// put back to `digests`. The intent of an earlier deletion that is still unsettled stays.
    func abandonIntent(_ host: String, restoring digests: [String]?, keepingPending: Bool) {
        do {
            try journal.update {
                $0.digests[host] = digests
                if !keepingPending { $0.pending.remove(host) }
            }
        } catch {
            SwiftyLogger.error("Failed to withdraw the deletion of the token of \(host): \(error)")
        }
    }

    /// Writes what a completed removal leaves to be remembered. `false` when the journal could not take it, which keeps
    /// the intent to be settled again.
    @discardableResult
    func noteDeleted(_ host: String) -> Bool {
        let date = Date.now
        var dates = deletionDates
        dates[host] = date
        // Past the cached one too, which a journal that was damaged and started over could otherwise reach again.
        let cached = excludedGenerations[host] ?? 0
        setExcludedRecordIDs(nil, forHost: host, generation: 0)
        defaults.set(dates, forKey: Self.deletionDatesKey)
        // A second copy, as for the date, should the journal be damaged.
        var digests = notedDigests
        digests[host] = deletedDigests[host]
        defaults.set(digests, forKey: Self.deletedDigestsKey)
        do {
            try journal.update {
                $0.pending.remove(host)
                $0.deleted[host] = date
                $0.generation[host] = max($0.generation[host] ?? 0, cached) + 1
            }
        } catch {
            SwiftyLogger.error("Failed to record that the token of \(host) was deleted: \(error)")
            return false
        }
        return true
    }

    /// Per host, the records that existed when its token was deleted, none of which may restore it. Unlike the date, this
    /// holds whatever the clock said or says. A deleted host without an entry is still waiting for its records to be
    /// listed, as is one whose list was made before the latest deletion the journal knows of.
    var excludedRecordIDs: [String: [String]] {
        // The generations are read first: they are written after their lists, so none is newer than the list read next.
        let tags = excludedGenerations
        let current = journal.entries.generation
        return cachedRecordIDs.filter { host, _ in tags[host] ?? 0 == current[host] ?? 0 }
    }

    func excludedRecordIDs(forHost host: String) -> [String]? {
        excludedRecordIDs[host]
    }

    /// How many deletions of the token of `host` were completed, which a list of its records is made for.
    func generation(forHost host: String) -> Int {
        journal.entries.generation[host] ?? 0
    }

    /// Caches `ids` as the list made for `generation`, or forgets the list.
    func setExcludedRecordIDs(_ ids: [String]?, forHost host: String, generation: Int) {
        var lists = cachedRecordIDs
        var tags = excludedGenerations
        lists[host] = ids
        tags[host] = ids == nil ? nil : generation
        // In this order, so that defaults saved between the two never pair a new generation with an old list.
        defaults.set(lists, forKey: Self.excludedRecordIDsKey)
        defaults.set(tags, forKey: Self.excludedGenerationsKey)
    }

    private var cachedRecordIDs: [String: [String]] {
        defaults.dictionary(forKey: Self.excludedRecordIDsKey) as? [String: [String]] ?? [:]
    }

    private var excludedGenerations: [String: Int] {
        defaults.dictionary(forKey: Self.excludedGenerationsKey) as? [String: Int] ?? [:]
    }

    /// Per host, digests of the latest tokens deleted, oldest first. An exchange may be recorded after its token
    /// was deleted, when no list of records could have held it. The journal's are the latest; the defaults may be older
    /// than they are, or hold what an older version kept nowhere else.
    var deletedDigests: [String: [String]] {
        notedDigests.merging(journal.entries.digests) { noted, journaled in
            Array((noted.filter { !journaled.contains($0) } + journaled).suffix(Self.maxDigestsPerHost))
        }
    }

    private var notedDigests: [String: [String]] {
        defaults.dictionary(forKey: Self.deletedDigestsKey) as? [String: [String]] ?? [:]
    }

    func isDeleted(_ token: AccessToken, forHost host: String) -> Bool {
        deletedDigests[host]?.contains(TokenRecordScanner.digest(of: token)) == true
    }
}
