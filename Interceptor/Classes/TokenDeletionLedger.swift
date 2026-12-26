import Foundation

/// What is remembered about deleted tokens, so that they do not come back. It is read anywhere, and written only by the
/// operations of `TokenKeychainWorker`, so that no write is lost to another.
struct TokenDeletionLedger: @unchecked Sendable {
    private static let deletionDatesKey = "TokenDeletionDates"
    private static let excludedRecordIDsKey = "ExcludedTokenRecordIDs"
    private static let deletedDigestsKey = "DeletedTokenDigests"
    static let maxDigestsPerHost = 20

    /// The consent defaults; `UserDefaults` is thread safe.
    let defaults: UserDefaults

    /// When each host's token was last deleted. Synced copies must not restore it.
    var deletionDates: [String: Date] {
        get { defaults.dictionary(forKey: Self.deletionDatesKey) as? [String: Date] ?? [:] }
        nonmutating set { defaults.set(newValue, forKey: Self.deletionDatesKey) }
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
