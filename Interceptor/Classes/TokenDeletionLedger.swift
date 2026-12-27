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

    /// What one read of the journal says, along with the defaults. A decision takes all it needs from one, so that a read
    /// that fails in between never leaves it with half of one view and half of another.
    struct Snapshot: Sendable {
        fileprivate let entries: TokenDeletionJournal.Entries
        fileprivate let notedDates: [String: Date]
        fileprivate let cachedRecordIDs: [String: [String]]
        fileprivate let excludedGenerations: [String: Int]
        fileprivate let notedDigests: [String: [String]]

        /// When each host's token was last deleted. Synced copies must not restore it.
        var deletionDates: [String: Date] {
            notedDates.merging(entries.deleted) { max($0, $1) }
        }

        /// Hosts whose token is being removed from this device. Listed before it goes, so that an app stopped before the
        /// date is written does not take a synced copy for one of a host never deleted.
        var pendingDeletions: Set<String> {
            entries.pending
        }

        /// The hosts no synced copy may be shown or copied for.
        var deletedHosts: Set<String> {
            Set(deletionDates.keys).union(pendingDeletions)
        }

        /// Per host, the records that existed when its token was deleted, none of which may restore it. Unlike the date,
        /// this holds whatever the clock said or says. A deleted host without an entry is still waiting for its records to
        /// be listed, as is one whose list was not made for the latest deletion the journal has counted. A deletion noted
        /// by an earlier version was not counted, and no list can be told to be made for it.
        var excludedRecordIDs: [String: [String]] {
            cachedRecordIDs.filter { host, _ in
                let current = generation(forHost: host)
                return current > 0 && excludedGenerations[host] == current
            }
        }

        /// How many deletions of the token of `host` were completed, which a list of its records is made for.
        func generation(forHost host: String) -> Int {
            entries.generation[host] ?? 0
        }

        /// Per host, digests of the latest tokens deleted, oldest first. An exchange may be recorded after its token was
        /// deleted, when no list of records could have held it. The journal's are the latest; the defaults may be older
        /// than they are, or hold what an older version kept nowhere else. A token being removed counts while it is pending.
        var deletedDigests: [String: [String]] {
            var journaled = entries.digests
            for (host, provisional) in entries.provisionalDigests where entries.pending.contains(host) {
                journaled[host] = TokenDeletionLedger.appending(provisional, to: journaled[host])
            }
            return notedDigests.merging(journaled) { noted, journaled in TokenDeletionLedger.appending(journaled, to: noted) }
        }

        func isDeleted(_ token: AccessToken, forHost host: String) -> Bool {
            deletedDigests[host]?.contains(TokenRecordScanner.digest(of: token)) == true
        }
    }

    /// What `recordIntent` found listed for a host before it, which `abandonIntent` goes back to.
    struct EarlierIntent {
        let wasPending: Bool
        let provisionalDigests: [String]?
    }

    /// Throws when the journal cannot be read now: nothing is then known of what was deleted, so nothing may be restored,
    /// stored or settled. A damaged one counts every token host as being deleted.
    func snapshot() throws -> Snapshot {
        // The generations are read first: they are written after their lists, so none is newer than the list read next.
        let tags = excludedGenerations
        let entries: TokenDeletionJournal.Entries
        switch journal.load() {
            case let .loaded(found): entries = found
            case .damaged: entries = .damaged
            case .unavailable: throw TokenStorageUnreadable()
        }
        return Snapshot(
            entries: entries, notedDates: notedDeletionDates, cachedRecordIDs: cachedRecordIDs, excludedGenerations: tags,
            notedDigests: notedDigests,
        )
    }

    /// The copy of the deletion dates in the defaults, which may be older than the journal's.
    var notedDeletionDates: [String: Date] {
        defaults.dictionary(forKey: Self.deletionDatesKey) as? [String: Date] ?? [:]
    }

    /// Lists `host` as being deleted, along with the `tokens` that are then deleted ones, in one write ahead of the
    /// Keychain. Throws when that is not written, so that nothing is removed without it.
    @discardableResult
    func recordIntent(_ host: String, of tokens: [AccessToken] = []) throws -> EarlierIntent {
        let digests = Set(tokens.map { TokenRecordScanner.digest(of: $0) })
        var earlier = EarlierIntent(wasPending: false, provisionalDigests: nil)
        do {
            try journal.update {
                earlier = EarlierIntent(wasPending: $0.pending.contains(host), provisionalDigests: $0.provisionalDigests[host])
                $0.pending.insert(host)
                guard !digests.isEmpty else { return }
                $0.provisionalDigests[host] = Self.appending(Array(digests), to: $0.provisionalDigests[host])
            }
        } catch {
            SwiftyLogger.error("Failed to record the deletion of the token of \(host): \(error)")
            throw TokenDeletionNotRecorded()
        }
        return earlier
    }

    /// The token of `host` is still stored, so it is not a deleted one. `false` when that is not written, which the next
    /// settlement finds out again.
    @discardableResult
    func withdrawIntent(_ host: String) -> Bool {
        do {
            try journal.update {
                $0.pending.remove(host)
                $0.provisionalDigests[host] = nil
            }
        } catch {
            SwiftyLogger.error("Failed to withdraw the deletion of the token of \(host): \(error)")
            return false
        }
        return true
    }

    /// The removal that `recordIntent` announced failed, so its token is not a deleted one. The intent of an `earlier`
    /// deletion that is still unsettled stays, with the digests it had.
    func abandonIntent(_ host: String, restoring earlier: EarlierIntent) {
        do {
            try journal.update {
                $0.provisionalDigests[host] = earlier.wasPending ? earlier.provisionalDigests : nil
                if !earlier.wasPending { $0.pending.remove(host) }
            }
        } catch {
            SwiftyLogger.error("Failed to withdraw the deletion of the token of \(host): \(error)")
        }
    }

    /// Writes what a completed removal leaves to be remembered. `false` when the journal could not take it, which keeps
    /// the intent to be settled again, and then the defaults are left as they were.
    @discardableResult
    func noteDeleted(_ host: String) -> Bool {
        let date = Date.now
        // Past the cached one too, which a journal that was damaged and started over could otherwise reach again.
        let cached = excludedGenerations[host] ?? 0
        let written: TokenDeletionJournal.Entries
        do {
            written = try journal.update {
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
        // Only what the journal has taken is noted in the defaults.
        cacheExcludedRecordIDs(nil, forHost: host, generation: 0)
        // A second copy of the date and the digests, should the journal be damaged.
        var dates = notedDeletionDates.merging(written.deleted) { max($0, $1) }
        dates[host] = date
        defaults.set(dates, forKey: Self.deletionDatesKey)
        var digests = notedDigests
        if let journaled = written.digests[host] { digests[host] = Self.appending(journaled, to: digests[host]) }
        defaults.set(digests, forKey: Self.deletedDigestsKey)
        return true
    }

    /// Caches `ids` as the list made for the latest deletion of the token of `host`. One that was never counted is
    /// counted first, so that the list is taken from then on. Throws, leaving no list, when that is not written.
    func setExcludedRecordIDs(_ ids: [String], forHost host: String) throws {
        var tag = try snapshot().generation(forHost: host)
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

    /// `digests` after those of `earlier` that are not among them, keeping the latest.
    fileprivate static func appending(_ digests: [String], to earlier: [String]?) -> [String] {
        Array(((earlier ?? []).filter { !digests.contains($0) } + digests).suffix(maxDigestsPerHost))
    }

    private var notedDigests: [String: [String]] {
        defaults.dictionary(forKey: Self.deletedDigestsKey) as? [String: [String]] ?? [:]
    }
}
