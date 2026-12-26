import Foundation
import Mudmouth
import SwiftData
import SwiftyLogger

/// The saved tokens: reading them, deleting them, and keeping deleted ones from coming back.
extension Tuberose {
    /// A host that cannot be read keeps the token it showed, and the others are loaded before this throws.
    func loadStoredTokens() throws {
        var isUnreadable = false
        // Capture configuration edits must not hide tokens that were already saved.
        let loaded = SSLProxyingListStore.defaultOptions.map(\.host).compactMap { host in
            do {
                return try storedToken(forHost: host)
            } catch {
                SwiftyLogger.error("Failed to read the token of \(host): \(error)")
                isUnreadable = true
                return tokens.first { $0.host == host }
            }
        }
        if loaded != tokens { tokens = loaded }
        if isUnreadable { throw TokenStorageUnreadable() }
    }

    /// `loadStoredTokens` outside a refresh, which would otherwise report the failure.
    func loadStoredTokensReportingFailure() {
        do { try loadStoredTokens() } catch { noteTokenRefreshFailure(error) }
    }

    /// `nil` only when no token is stored. An unreadable item is not a missing one, and throws rather than be replaced with
    /// older synced data.
    private func storedToken(forHost host: String) throws -> AccessToken? {
        if let local = try storage.token(forHost: host) { return local }
        // A token deleted here must not come back from iCloud.
        guard deletionDates[host] == nil,
              let legacy = try? storage.legacyToken(forHost: host) else { return nil }
        // Copy previously synced data without deleting the cloud/other-device copy.
        try? storage.setToken(legacy, forHost: host)
        return legacy
    }
}

/// Deletion never requires consent: a user who has withdrawn must still be able to erase their data.
extension Tuberose {
    private static let deletionDatesKey = "TokenDeletionDates"
    private static let excludedRecordIDsKey = "ExcludedTokenRecordIDs"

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

    /// Deletes this device's token for one host. Copies already in iCloud Keychain are kept but ignored.
    func deleteToken(forHost host: String) throws {
        try storage.deleteToken(forHost: host)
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
    func updateTokenDeletionBoundaries(in container: ModelContainer) async throws -> [String: Set<UUID>] {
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
        return excludedTokenRecordIDs.mapValues { Set($0.compactMap(UUID.init(uuidString:))) }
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
