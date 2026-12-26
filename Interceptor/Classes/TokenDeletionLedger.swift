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

    /// Lists `host` as being deleted, along with the `tokens` that are then deleted ones, in one write ahead of the
    /// Keychain. Throws when that is not written, so that nothing is removed without it.
    func recordIntent(_ host: String, of tokens: [AccessToken] = []) throws {
        let digests = Set(tokens.map { TokenRecordScanner.digest(of: $0) })
        do {
            try journal.update {
                $0.pending.insert(host)
                guard !digests.isEmpty else { return }
                $0.provisionalDigests[host] = Self.appending(Array(digests), to: $0.provisionalDigests[host])
            }
        } catch {
            SwiftyLogger.error("Failed to record the deletion of the token of \(host): \(error)")
            throw TokenDeletionNotRecorded()
        }
    }

    /// The token of `host` is still stored, so it is not a deleted one. Should this not be written, the next settlement
    /// finds that out again.
    func withdrawIntent(_ host: String) {
        do {
            try journal.update {
                $0.pending.remove(host)
                $0.provisionalDigests[host] = nil
            }
        } catch {
            SwiftyLogger.error("Failed to withdraw the deletion of the token of \(host): \(error)")
        }
    }

    /// The removal that `recordIntent` announced failed, so its token is not a deleted one. The intent of an earlier
    /// deletion that is still unsettled stays, with the `provisional` digests it had.
    func abandonIntent(_ host: String, restoring provisional: [String]?, keepingPending: Bool) {
        do {
            try journal.update {
                $0.provisionalDigests[host] = keepingPending ? provisional : nil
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
        cacheExcludedRecordIDs(nil, forHost: host, generation: 0)
        defaults.set(dates, forKey: Self.deletionDatesKey)
        // A second copy, as for the date, should the journal be damaged.
        var digests = notedDigests
        digests[host] = deletedDigests[host]
        defaults.set(digests, forKey: Self.deletedDigestsKey)
        do {
            try journal.update {
                if let provisional = $0.provisionalDigests.removeValue(forKey: host) {
                    $0.digests[host] = Self.appending(provisional, to: $0.digests[host])
                }
                $0.pending.remove(host)
                $0.deleted[host] = date
                $0.generation[host] = Self.generation(after: max($0.generation[host] ?? 0, cached))
            }
        } catch {
            SwiftyLogger.error("Failed to record that the token of \(host) was deleted: \(error)")
            return false
        }
        return true
    }

    /// Per host, the records that existed when its token was deleted, none of which may restore it. Unlike the date, this
    /// holds whatever the clock said or says. A deleted host without an entry is still waiting for its records to be
    /// listed, as is one whose list was not made for the latest deletion the journal has counted. A deletion noted by an
    /// earlier version was not counted, and no list can be told to be made for it.
    var excludedRecordIDs: [String: [String]] {
        // The generations are read first: they are written after their lists, so none is newer than the list read next.
        let tags = excludedGenerations
        let current = journal.entries.generation
        return cachedRecordIDs.filter { host, _ in
            guard let generation = current[host], generation > 0 else { return false }
            return tags[host] == generation
        }
    }

    func excludedRecordIDs(forHost host: String) -> [String]? {
        excludedRecordIDs[host]
    }

    /// How many deletions of the token of `host` were completed, which a list of its records is made for.
    func generation(forHost host: String) -> Int {
        journal.entries.generation[host] ?? 0
    }

    /// Caches `ids` as the list made for the latest deletion of the token of `host`. One that was never counted is
    /// counted first, so that the list is taken from then on. Throws, leaving no list, when that is not written.
    func setExcludedRecordIDs(_ ids: [String], forHost host: String) throws {
        var tag = generation(forHost: host)
        if tag == 0 {
            // Past the cached one, as in `noteDeleted`.
            let cached = excludedGenerations[host] ?? 0
            try journal.update {
                let counted = $0.generation[host] ?? 0
                tag = counted > 0 ? counted : Self.generation(after: cached)
                $0.generation[host] = tag
            }
        }
        cacheExcludedRecordIDs(ids, forHost: host, generation: tag)
    }

    /// Checked, as a journal can hold any number. Starts over at 1, 0 standing for none.
    private static func generation(after current: Int) -> Int {
        current == .max ? 1 : max(current, 0) + 1
    }

    /// Caches `ids` as the list made for `generation`, or forgets the list.
    private func cacheExcludedRecordIDs(_ ids: [String]?, forHost host: String, generation: Int) {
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
    /// than they are, or hold what an older version kept nowhere else. A token being removed counts while it is pending.
    var deletedDigests: [String: [String]] {
        let entries = journal.entries
        var journaled = entries.digests
        for (host, provisional) in entries.provisionalDigests where entries.pending.contains(host) {
            journaled[host] = Self.appending(provisional, to: journaled[host])
        }
        return notedDigests.merging(journaled) { noted, journaled in Self.appending(journaled, to: noted) }
    }

    /// `digests` after those of `earlier` that are not among them, keeping the latest.
    private static func appending(_ digests: [String], to earlier: [String]?) -> [String] {
        Array(((earlier ?? []).filter { !digests.contains($0) } + digests).suffix(maxDigestsPerHost))
    }

    private var notedDigests: [String: [String]] {
        defaults.dictionary(forKey: Self.deletedDigestsKey) as? [String: [String]] ?? [:]
    }

    func isDeleted(_ token: AccessToken, forHost host: String) -> Bool {
        deletedDigests[host]?.contains(TokenRecordScanner.digest(of: token)) == true
    }
}
