import Foundation
import Mudmouth
import SwiftData
import SwiftyLogger

/// What one read of the stored tokens found. Reading writes nothing, so it can be made off the main actor and thrown away.
private struct StoredTokenRead: Sendable {
    let hosts: [String]
    var local: [String: AccessToken] = [:]
    /// Synced by an old version, for hosts with no token on this device and none deleted here.
    var legacy: [String: AccessToken] = [:]
    var unreadable: Set<String> = []

    /// An unreadable item is not a missing one, and is not to be replaced with older synced data.
    init(hosts: [String], deleted: Set<String>, from storage: any TokenStorage) {
        self.hosts = hosts
        for host in hosts {
            do {
                if let token = try storage.token(forHost: host) {
                    local[host] = token
                } else if !deleted.contains(host), let token = try? storage.legacyToken(forHost: host) {
                    legacy[host] = token
                }
            } catch {
                SwiftyLogger.error("Failed to read the token of \(host): \(error)")
                unreadable.insert(host)
            }
        }
    }
}

/// The saved tokens: reading them, deleting them, and keeping deleted ones from coming back.
extension Tuberose {
    /// A host that cannot be read keeps the token it showed, and the others are loaded before this throws.
    func loadStoredTokens() throws {
        tokenLoadGeneration += 1
        try show(storedTokenReader()())
    }

    /// `loadStoredTokens` outside a refresh, which would otherwise report the failure.
    func loadStoredTokensReportingFailure() {
        do { try loadStoredTokens() } catch { noteTokenRefreshFailure(error) }
    }

    /// `loadStoredTokensReportingFailure` for the launch, with the Keychain read off the main actor. What was read is thrown
    /// away if consent was withdrawn or the tokens were loaded again meanwhile, and read again if one was deleted.
    func loadStoredTokensOffMain() async {
        let consent = consentGeneration
        let loads = tokenLoadGeneration
        var isWanted: Bool { isConsentGranted && consent == consentGeneration && loads == tokenLoadGeneration }
        while isWanted {
            let deletions = tokenDeletionGeneration
            let read = await Task.detached(priority: .userInitiated, operation: storedTokenReader()).value
            guard isWanted else { return }
            // It may hold the deleted one, but the others are still to be shown.
            guard deletions == tokenDeletionGeneration else { continue }
            do { try show(read) } catch { noteTokenRefreshFailure(error) }
            return
        }
    }

    /// A read with what it needs from the main actor already taken.
    private func storedTokenReader() -> @Sendable () -> StoredTokenRead {
        // Capture configuration edits must not hide tokens that were already saved.
        let hosts = SSLProxyingListStore.defaultOptions.map(\.host)
        // A token deleted here must not come back from iCloud.
        let deleted = Set(deletionDates.keys)
        return { [storage] in StoredTokenRead(hosts: hosts, deleted: deleted, from: storage) }
    }

    private func show(_ read: StoredTokenRead) throws {
        let loaded = read.hosts.compactMap { host -> AccessToken? in
            if read.unreadable.contains(host) { return tokens.first { $0.host == host } }
            if let token = read.local[host] { return token }
            guard let legacy = read.legacy[host] else { return nil }
            // Copy previously synced data without deleting the cloud/other-device copy.
            try? storage.setToken(legacy, forHost: host)
            return legacy
        }
        if loaded != tokens { tokens = loaded }
        if !read.unreadable.isEmpty { throw TokenStorageUnreadable() }
    }
}

/// Deletion never requires consent: a user who has withdrawn must still be able to erase their data.
extension Tuberose {
    private static let deletionDatesKey = "TokenDeletionDates"
    private static let excludedRecordIDsKey = "ExcludedTokenRecordIDs"
    private static let deletedDigestsKey = "DeletedTokenDigests"
    static let maxDeletedDigestsPerHost = 20

    /// When each host's token was last deleted. Synced copies must not restore it.
    private var deletionDates: [String: Date] {
        consentStore.dictionary(forKey: Self.deletionDatesKey) as? [String: Date] ?? [:]
    }

    /// Per host, the records that existed when its token was deleted, none of which may restore it. Unlike the date, this
    /// holds whatever the clock said or says. A deleted host without an entry is still waiting for its records to be listed.
    private var excludedTokenRecordIDs: [String: [String]] {
        get { consentStore.dictionary(forKey: Self.excludedRecordIDsKey) as? [String: [String]] ?? [:] }
        set { consentStore.set(newValue, forKey: Self.excludedRecordIDsKey) }
    }

    /// Per host, digests of the latest tokens deleted, oldest first. An exchange may be recorded after its token
    /// was deleted, when no list of records could have held it.
    private var deletedTokenDigests: [String: [String]] {
        get { consentStore.dictionary(forKey: Self.deletedDigestsKey) as? [String: [String]] ?? [:] }
        set { consentStore.set(newValue, forKey: Self.deletedDigestsKey) }
    }

    func isDeletedToken(_ token: AccessToken, forHost host: String) -> Bool {
        deletedTokenDigests[host]?.contains(TokenRecordScanner.digest(of: token)) == true
    }

    private func rememberDeletedTokens(_ deleted: [AccessToken], forHost host: String) {
        let digests = Set(deleted.map { TokenRecordScanner.digest(of: $0) })
        guard !digests.isEmpty else { return }
        let kept = (deletedTokenDigests[host] ?? []).filter { !digests.contains($0) }
        deletedTokenDigests[host] = Array((kept + digests).suffix(Self.maxDeletedDigestsPerHost))
    }

    /// Deletes this device's token for one host. Copies already in iCloud Keychain are kept but ignored.
    func deleteToken(forHost host: String) throws {
        let remembered = deletedTokenDigests
        // Before the token goes. One that cannot be read is deleted all the same.
        let stored = try? storage.token(forHost: host)
        rememberDeletedTokens([stored, tokens.first { $0.host == host }].compactMap(\.self), forHost: host)
        do {
            try storage.deleteToken(forHost: host)
        } catch {
            // It is still stored, so it is not a deleted one.
            deletedTokenDigests = remembered
            throw error
        }
        // What a scan already under way finds may be what is deleted here.
        tokenDeletionGeneration += 1
        cancelTokenRefresh()
        excludedTokenRecordIDs[host] = nil
        consentStore.set(deletionDates.merging([host: .now]) { $1 }, forKey: Self.deletionDatesKey)
        lastProcessedRecordDate[host] = nil
        tokens.removeAll { $0.host == host }
        if Self.tokenHosts.contains(host) { listExcludedRecordsSoon() }
    }

    /// Attempts every host before reporting the first failure.
    func clearAllStoredTokens() throws {
        var firstError: (any Error)?
        // Hosts the user removed from the list may still have a token, so include the defaults.
        var seen = Set<String>()
        let hosts = (SSLProxyingListStore.defaultOptions + options).map(\.host).filter { seen.insert($0).inserted }
        for host in hosts {
            do { try deleteToken(forHost: host) } catch { firstError = firstError ?? error }
        }
        if let firstError { throw firstError }
    }

    /// Lists the records a deletion left in `container`, and forgets the listed ones that are gone. Returns what a scan
    /// has to leave out, and throws rather than let one run without knowing it.
    @discardableResult
    func updateTokenDeletionBoundaries(in container: ModelContainer) async throws -> TokenRecordScanner.Exclusions {
        let dates = deletionDates
        let listed = excludedTokenRecordIDs
        // `nil` for a host whose records are still to be listed.
        let wanted = Self.tokenHosts.filter { dates[$0] != nil && listed[$0]?.isEmpty != true }
            .map { (host: $0, ids: listed[$0]?.compactMap(UUID.init(uuidString:))) }
        if !wanted.isEmpty {
            let found = try await detachedCancellable { [historyLockURL] in
                try wanted.map { host, ids in
                    try (host: host, ids: TokenRecordScanner.recordIDs(of: host, among: ids, in: container, lockURL: historyLockURL))
                }
            }
            var updated = excludedTokenRecordIDs
            for (host, ids) in found {
                // A later deletion has its own list to make, and a list made meanwhile stays.
                guard deletionDates[host] == dates[host], listed[host] != nil || updated[host] == nil else { continue }
                updated[host] = ids.map(\.uuidString)
            }
            excludedTokenRecordIDs = updated
        }
        return TokenRecordScanner.Exclusions(
            records: excludedTokenRecordIDs.mapValues { Set($0.compactMap(UUID.init(uuidString:))) },
            tokenDigests: deletedTokenDigests.mapValues(Set.init),
        )
    }

    /// Right away, so that what is captured from now on is not taken for what was there. A history that cannot be read now
    /// is asked again by the next refresh.
    private func listExcludedRecordsSoon() {
        Task { [weak self] in
            guard let self else { return }
            do {
                try await historyStorage.withHistoryContainer { container, _ in
                    _ = try await self.updateTokenDeletionBoundaries(in: container)
                }
            } catch {
                SwiftyLogger.error("Failed to list the records of a deleted token: \(error)")
            }
        }
    }
}
