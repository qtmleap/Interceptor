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

    /// Lists `host` as being deleted, ahead of the Keychain. Throws when that is not written, so that nothing is removed
    /// without it.
    func recordIntent(_ host: String) throws {
        do {
            try journal.update { $0.pending.insert(host) }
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

    /// Writes what a completed removal leaves to be remembered. `false` when the journal could not take it, which keeps
    /// the intent to be settled again.
    @discardableResult
    func noteDeleted(_ host: String) -> Bool {
        let date = Date.now
        var dates = deletionDates
        dates[host] = date
        excludedRecordIDs[host] = nil
        defaults.set(dates, forKey: Self.deletionDatesKey)
        do {
            try journal.update {
                $0.pending.remove(host)
                $0.deleted[host] = date
            }
        } catch {
            SwiftyLogger.error("Failed to record that the token of \(host) was deleted: \(error)")
            return false
        }
        return true
    }

    /// Per host, the records that existed when its token was deleted, none of which may restore it. Unlike the date, this
    /// holds whatever the clock said or says. A deleted host without an entry is still waiting for its records to be listed.
    var excludedRecordIDs: [String: [String]] {
        get { defaults.dictionary(forKey: Self.excludedRecordIDsKey) as? [String: [String]] ?? [:] }
        nonmutating set { defaults.set(newValue, forKey: Self.excludedRecordIDsKey) }
    }

    /// Per host, digests of the latest tokens deleted, oldest first. An exchange may be recorded after its token
    /// was deleted, when no list of records could have held it.
    var deletedDigests: [String: [String]] {
        get { defaults.dictionary(forKey: Self.deletedDigestsKey) as? [String: [String]] ?? [:] }
        nonmutating set { defaults.set(newValue, forKey: Self.deletedDigestsKey) }
    }

    func isDeleted(_ token: AccessToken, forHost host: String) -> Bool {
        deletedDigests[host]?.contains(TokenRecordScanner.digest(of: token)) == true
    }

    func rememberDeleted(_ deleted: [AccessToken], forHost host: String) {
        let digests = Set(deleted.map { TokenRecordScanner.digest(of: $0) })
        guard !digests.isEmpty else { return }
        let kept = (deletedDigests[host] ?? []).filter { !digests.contains($0) }
        deletedDigests[host] = Array((kept + digests).suffix(Self.maxDigestsPerHost))
    }
}
