import Foundation
import Mudmouth
import SwiftData
import SwiftyLogger

/// The saved tokens: loading them and storing what was captured.
extension Tuberose {
    /// Shows the stored tokens. A host that cannot be read keeps the token it showed, and the others are loaded before
    /// this throws. What was read is thrown away if consent was withdrawn or a later load was asked for meanwhile, and
    /// read again if a token was deleted.
    func loadStoredTokens() async throws {
        let consent = consentGeneration
        tokenLoadGeneration += 1
        let load = tokenLoadGeneration
        var isWanted: Bool { isConsentGranted && consent == consentGeneration && load == tokenLoadGeneration }
        // Capture configuration edits must not hide tokens that were already saved.
        let hosts = SSLProxyingListStore.defaultOptions.map(\.host)
        while isWanted {
            let deletions = tokenDeletionGeneration
            let read = await tokenKeychain.read(hosts, ledger: tokenLedger)
            guard isWanted else { return }
            // It may hold the deleted one, but the others are still to be shown.
            guard deletions == tokenDeletionGeneration else { continue }
            show(read)
            if !read.legacy.isEmpty {
                await tokenKeychain.migrate(read.legacy, after: deletions, consent: consent, ledger: tokenLedger)
            }
            // Thrown, so that it is asked again: a synced copy may still be missing.
            if !read.unreadable.isEmpty || read.isDeletionUnknown { throw TokenStorageUnreadable() }
            return
        }
    }

    /// `loadStoredTokens` outside a refresh, which would otherwise report the failure.
    func loadStoredTokensReportingFailure() async {
        do { try await loadStoredTokens() } catch { noteTokenRefreshFailure(error) }
    }

    private func show(_ read: StoredTokenRead) {
        let loaded = read.hosts.compactMap { host -> AccessToken? in
            if read.unreadable.contains(host) { return tokens.first { $0.host == host } }
            return read.local[host] ?? read.legacy[host]
        }
        if loaded != tokens { tokens = loaded }
    }

    /// Stores what a scan found, unless the history it read has been reset or closed for recovery meanwhile, or a token
    /// was deleted since `deletions`, the `tokenDeletionGeneration` of when it started, or consent withdrawn since
    /// `consent`, the `consentGeneration` of then.
    func applyScanResults(
        _ results: [TokenRecordScanner.Result], from generation: Int, deletions: Int? = nil, consent: Int? = nil,
    ) async throws {
        // Before anything suspends.
        let consent = consent ?? consentGeneration
        // One at a time, so that each is compared with what the one before it managed to store.
        let previous = tokenApplication
        let (turn, finished) = AsyncStream.makeStream(of: Void.self)
        tokenApplication = Task { for await _ in turn {} }
        defer { finished.finish() }
        await previous?.value
        try Task.checkCancellation()
        // Consent and deletions may have changed while parsing or waiting.
        try requireConsent()
        guard consent == consentGeneration, historyStorage.isCurrent(generation),
              deletions == nil || deletions == tokenDeletionGeneration else { return }
        // An overlapping refresh already handled something at least as new.
        let newer = results.filter { $0.newest > (lastProcessedRecordDate[$0.host] ?? .distantPast) }
        let processed = lastProcessedRecordDate
        // Noted before the write, so that a deletion or withdrawal made during it also forgets these.
        for result in newer {
            lastProcessedRecordDate[result.host] = result.newest
        }
        let outcome = await tokenKeychain.store(
            newer, after: deletions ?? tokenDeletionGeneration, consent: consent, ledger: tokenLedger,
        )
        let isCurrent = historyStorage.isCurrent(generation)
        // What was not stored is looked at again.
        for result in newer where !isCurrent || !outcome.handled.contains(result.host) {
            if lastProcessedRecordDate[result.host] == result.newest { lastProcessedRecordDate[result.host] = processed[result.host] }
        }
        finished.finish()
        guard consent == consentGeneration, isConsentGranted else { return }
        // Also after a failed write, so that what is stored is shown.
        do { try await loadStoredTokens() } catch { throw outcome.failure ?? error }
        if let failure = outcome.failure { throw failure }
    }
}

/// Deletion never requires consent: a user who has withdrawn must still be able to erase their data.
extension Tuberose {
    static let maxDeletedDigestsPerHost = TokenDeletionLedger.maxDigestsPerHost

    var tokenLedger: TokenDeletionLedger {
        TokenDeletionLedger(defaults: consentStore, journal: tokenDeletionJournal)
    }

    /// Advanced by every token deletion, so that a scan under way across one is not applied.
    var tokenDeletionGeneration: Int {
        tokenKeychain.deletionGeneration
    }

    /// Deletes this device's token for one host. Copies already in iCloud Keychain are kept but ignored.
    func deleteToken(forHost host: String) async throws {
        try await deleteTokens(forHosts: [host])
    }

    /// Attempts every host before reporting the first failure. Without `listingExcludedRecords`, no task is left to list
    /// the records of the deleted tokens: the caller erases the history, or the next refresh lists them.
    func clearAllStoredTokens(listingExcludedRecords: Bool = true) async throws {
        // Hosts the user removed from the list may still have a token, so include the defaults.
        var seen = Set<String>()
        let hosts = (SSLProxyingListStore.defaultOptions + options).map(\.host).filter { seen.insert($0).inserted }
        try await deleteTokens(forHosts: hosts, listingExcludedRecords: listingExcludedRecords)
    }

    private func deleteTokens(forHosts hosts: [String], listingExcludedRecords: Bool = true) async throws {
        // What a scan already under way finds may be what is deleted here.
        cancelTokenRefresh()
        let outcome = await tokenKeychain.delete(hosts, shown: tokens, ledger: tokenLedger)
        for host in outcome.deleted {
            lastProcessedRecordDate[host] = nil
        }
        tokens.removeAll { outcome.deleted.contains($0.host) }
        if listingExcludedRecords, outcome.deleted.contains(where: Self.tokenHosts.contains) { listExcludedRecordsSoon() }
        if let failure = outcome.failure { throw failure }
    }

    /// Lists the records a deletion left in `container`, and forgets the listed ones that are gone. Returns what a scan
    /// has to leave out, including every host whose deletion is still unsettled, and throws rather than let one run without
    /// knowing it.
    @discardableResult
    func updateTokenDeletionBoundaries(in container: ModelContainer) async throws -> TokenRecordScanner.Exclusions {
        let ledger = tokenLedger
        let before = try await settledTokenDeletions(ledger)
        let dates = before.deletionDates
        let listed = before.excludedRecordIDs
        // `nil` for a host whose records are still to be listed.
        let wanted = Self.tokenHosts.filter { dates[$0] != nil && listed[$0]?.isEmpty != true }
            .map { (host: $0, ids: listed[$0]?.compactMap(UUID.init(uuidString:))) }
        if !wanted.isEmpty {
            let found = try await detachedCancellable { [historyLockURL] in
                try wanted.map { host, ids in
                    try (host: host, ids: TokenRecordScanner.recordIDs(of: host, among: ids, in: container, lockURL: historyLockURL))
                }
            }
            let failure: (any Error)? = await tokenKeychain.perform { _ in
                var failure: (any Error)?
                do {
                    let now = try ledger.snapshot()
                    for (host, ids) in found {
                        // A later deletion has its own list to make, and a list made meanwhile stays.
                        guard now.generation(forHost: host) == before.generation(forHost: host),
                              now.deletionDates[host] == dates[host],
                              listed[host] != nil || now.excludedRecordIDs[host] == nil else { continue }
                        do { try ledger.setExcludedRecordIDs(ids.map(\.uuidString), forHost: host) } catch { failure = failure ?? error }
                    }
                } catch {
                    failure = error
                }
                return failure
            }
            // Without its list, a scan could restore the deleted token.
            if let failure { throw failure }
        }
        let after = try wanted.isEmpty ? before : ledger.snapshot()
        return TokenRecordScanner.Exclusions(
            records: after.excludedRecordIDs.mapValues { Set($0.compactMap(UUID.init(uuidString:))) },
            tokenDigests: after.deletedDigests.mapValues(Set.init),
            hosts: before.pendingDeletions.union(after.pendingDeletions),
        )
    }

    /// What was deleted, once what a stopped process left was settled, so that its records are listed too.
    private func settledTokenDeletions(_ ledger: TokenDeletionLedger) async throws -> TokenDeletionLedger.Snapshot {
        let snapshot = try ledger.snapshot()
        guard !snapshot.pendingDeletions.isEmpty else { return snapshot }
        await tokenKeychain.settleDeletions(ledger: ledger)
        return try ledger.snapshot()
    }

    /// Once the whole history was erased, no record is left to leave out for the deletions made by `dates`, and what is
    /// captured from now on must not be listed for them. A later deletion has its own list to make.
    func noteNoRecordsLeft(of dates: [String: Date]) async {
        let ledger = tokenLedger
        await tokenKeychain.perform { _ in
            // Should the journal not be readable now, the next refresh lists what is recorded by then.
            guard let current = try? ledger.snapshot().deletionDates else { return }
            for (host, date) in dates where current[host] == date {
                // Should this not be written, the next refresh lists what is recorded by then.
                do { try ledger.setExcludedRecordIDs([], forHost: host) } catch {
                    SwiftyLogger.error("Failed to note that no record of \(host) is left: \(error)")
                }
            }
        }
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
