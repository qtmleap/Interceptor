import Foundation
import Mudmouth
import os
import SwiftyLogger

/// What one read of the stored tokens found. Reading writes nothing, so it can be thrown away.
struct StoredTokenRead: Sendable {
    let hosts: [String]
    var local: [String: AccessToken] = [:]
    /// Synced by an old version, for hosts with no token on this device and none deleted here.
    var legacy: [String: AccessToken] = [:]
    var unreadable: Set<String> = []
    /// What was deleted could not be read, so no synced copy was looked for.
    var isDeletionUnknown = false

    /// An unreadable item is not a missing one, and is not to be replaced with older synced data. `deleted` is `nil` when
    /// it is not known.
    init(hosts: [String], deleted: Set<String>?, from storage: any TokenStorage) {
        self.hosts = hosts
        isDeletionUnknown = deleted == nil
        for host in hosts {
            do {
                if let token = try storage.token(forHost: host) {
                    local[host] = token
                } else if let deleted, !deleted.contains(host), let token = try? storage.legacyToken(forHost: host) {
                    legacy[host] = token
                }
            } catch {
                SwiftyLogger.error("Failed to read the token of \(host): \(error)")
                unreadable.insert(host)
            }
        }
    }
}

/// The only way to the stored tokens. The Keychain blocks, so it is used off the main actor, one operation at a time, in
/// the order asked for. A write checks inside its operation that no deletion was asked for and consent was not withdrawn
/// since what it stores was found, so that it never brings a deleted token back or outlives the consent.
@MainActor
final class TokenKeychainWorker {
    private let storage: any TokenStorage
    private let queue = DispatchQueue(label: "TokenKeychainWorker", qos: .userInitiated)
    /// Advanced by every deletion, when it is asked for and again as it ends, and when one left unfinished is settled, so
    /// that nothing found before or during one is stored or shown.
    private let deletions = OSAllocatedUnfairLock(initialState: 0)

    /// Advanced by every withdrawal of consent, so that nothing found before one is stored, even once granted again.
    private let withdrawals = OSAllocatedUnfairLock(initialState: 0)

    var deletionGeneration: Int {
        deletions.withLock { $0 }
    }

    var consentGeneration: Int {
        withdrawals.withLock { $0 }
    }

    init(storage: any TokenStorage) {
        self.storage = storage
    }

    /// `operation` is queued before this first suspends, which keeps operations in the order of the calls.
    func perform<Value: Sendable>(_ operation: @escaping @Sendable (any TokenStorage) -> Value) async -> Value {
        await withCheckedContinuation { continuation in
            queue.async { [storage] in continuation.resume(returning: operation(storage)) }
        }
    }

    /// Takes effect at once, also for an operation already running.
    func invalidateConsent() {
        withdrawals.withLock { $0 += 1 }
    }

    /// The drains asked for so far, so that a test knows when one is waiting.
    private(set) var drainCount = 0

    /// Returns once every operation asked for before this has ended.
    func drain() async {
        // Seen by others only once the operation is queued, as nothing suspends in between.
        drainCount += 1
        await perform { _ in }
    }

    /// Whether what was found at these generations may still be stored. The storage asks right before each change, as a
    /// read ahead of it may have blocked for long.
    private func writeAuthorization(
        after deletion: Int, consent: Int, ledger: TokenDeletionLedger,
    ) -> @Sendable () -> Bool {
        { [deletions, withdrawals] in
            deletions.withLock { $0 } == deletion && withdrawals.withLock { $0 } == consent
                && CaptureAuthorization.isGranted(in: ledger.defaults)
        }
    }

    func read(_ hosts: [String], ledger: TokenDeletionLedger) async -> StoredTokenRead {
        await perform { [deletions] storage in
            // One view for both. Settling only moves a host from being deleted to deleted, or withdraws the intent of a
            // token that is still here and so is shown from this device.
            let snapshot = try? ledger.snapshot()
            if let snapshot { _ = Self.settle(snapshot.pendingDeletions, in: storage, ledger: ledger, advancing: deletions) }
            // A token deleted here must not come back from iCloud.
            return StoredTokenRead(hosts: hosts, deleted: snapshot?.deletedHosts, from: storage)
        }
    }

    /// Settles what a stopped process left, for a reader of the ledger that reads no token. Returns the hosts that could
    /// not be settled, which is every token host, with nothing written, when the journal cannot be read now.
    @discardableResult
    func settleDeletions(ledger: TokenDeletionLedger) async -> Set<String> {
        await perform { [deletions] storage in
            guard let snapshot = try? ledger.snapshot() else { return Set(Tuberose.tokenHosts) }
            return Self.settle(snapshot.pendingDeletions, in: storage, ledger: ledger, advancing: deletions)
        }
    }

    /// Operations run one at a time and a deletion withdraws its own intent, so what one finds `pending` was left by a
    /// process that stopped meanwhile. A token that cannot be read leaves its intent. A deletion established here advances
    /// `deletions`, as what is being read or scanned meanwhile may hold the deleted token. Returns what stays pending.
    private nonisolated static func settle(
        _ pending: Set<String>, in storage: any TokenStorage, ledger: TokenDeletionLedger,
        advancing deletions: OSAllocatedUnfairLock<Int>,
    ) -> Set<String> {
        var unsettled: Set<String> = []
        for host in pending {
            do {
                if try storage.token(forHost: host) == nil {
                    if ledger.noteDeleted(host) {
                        deletions.withLock { $0 += 1 }
                    } else {
                        unsettled.insert(host)
                    }
                } else if !ledger.withdrawIntent(host) {
                    // Still stored, so it was not deleted.
                    unsettled.insert(host)
                }
            } catch {
                SwiftyLogger.error("Failed to read the token of \(host): \(error)")
                unsettled.insert(host)
            }
        }
        return unsettled
    }

    /// Copies tokens synced by an old version to this device, without deleting the cloud/other-device copy.
    func migrate(
        _ legacy: [String: AccessToken], after generation: Int, consent: Int, ledger: TokenDeletionLedger,
    ) async {
        let isAuthorized = writeAuthorization(after: generation, consent: consent, ledger: ledger)
        await perform { storage in
            // Copied by a later load, should what was deleted not be readable now.
            guard let deleted = try? ledger.snapshot().deletedHosts else { return }
            for (host, token) in legacy {
                guard isAuthorized() else { return }
                guard !deleted.contains(host) else { continue }
                // A token stored since the read is newer than the synced one.
                do {
                    if try storage.token(forHost: host) == nil {
                        _ = try storage.setToken(token, forHost: host, shouldWrite: isAuthorized)
                    }
                } catch {
                    SwiftyLogger.error("Failed to copy the synced token of \(host): \(error)")
                }
            }
        }
    }

    /// Stores what a scan found. Returns the hosts dealt with, and the first failure. A host whose stored token cannot be
    /// read is left as it is, and the others are still stored; a failed write stops there.
    func store(
        _ results: [TokenRecordScanner.Result], after generation: Int, consent: Int, ledger: TokenDeletionLedger,
    ) async -> (handled: Set<String>, failure: (any Error)?) {
        let isAuthorized = writeAuthorization(after: generation, consent: consent, ledger: ledger)
        return await perform { storage in
            let snapshot: TokenDeletionLedger.Snapshot
            // Nothing is stored without knowing what was deleted, and what is not handled is looked at again.
            do { snapshot = try ledger.snapshot() } catch { return ([], error) }
            var handled: Set<String> = []
            var readFailure: (any Error)?
            for result in results {
                guard isAuthorized() else { break }
                // Not settled yet, so it is looked at again.
                guard !snapshot.pendingDeletions.contains(result.host) else { continue }
                // The scan left out what was deleted, whenever the clock says it was captured. Asked again before storing.
                if let token = result.match?.token, !snapshot.isDeleted(token, forHost: result.host) {
                    let stored: AccessToken?
                    do { stored = try storage.token(forHost: result.host) } catch {
                        // Not known to be missing or older, so it is not replaced.
                        SwiftyLogger.error("Failed to read the token of \(result.host): \(error)")
                        readFailure = readFailure ?? error
                        continue
                    }
                    if stored != token {
                        do {
                            // Not written, so not handled: withdrawn or deleted while a read blocked.
                            guard try storage.setToken(token, forHost: result.host, shouldWrite: isAuthorized) else { break }
                        } catch {
                            return (handled, readFailure ?? error)
                        }
                    }
                }
                handled.insert(result.host)
            }
            return (handled, readFailure)
        }
    }

    /// Deletes this device's tokens, attempting every host. `shown` are the tokens on display, which are remembered as
    /// deleted along with the stored ones. Returns the hosts deleted and the first failure.
    func delete(
        _ hosts: [String], shown: [AccessToken], ledger: TokenDeletionLedger,
    ) async -> (deleted: Set<String>, failure: (any Error)?) {
        deletions.withLock { $0 += 1 }
        return await perform { [deletions] storage in
            var deleted: Set<String> = []
            var firstFailure: (any Error)?
            for host in hosts {
                // Before the token goes. One that cannot be read is deleted all the same.
                let stored = try? storage.token(forHost: host)
                let earlier: TokenDeletionLedger.EarlierIntent
                do {
                    earlier = try ledger.recordIntent(host, of: [stored, shown.first { $0.host == host }].compactMap(\.self))
                } catch {
                    firstFailure = firstFailure ?? error
                    continue
                }
                do {
                    try storage.deleteToken(forHost: host)
                } catch {
                    // It is still stored, so it is not a deleted one.
                    ledger.abandonIntent(host, restoring: earlier)
                    firstFailure = firstFailure ?? error
                    continue
                }
                ledger.noteDeleted(host)
                deleted.insert(host)
            }
            // Here rather than on return: a write queued behind this one runs before the caller resumes.
            deletions.withLock { $0 += 1 }
            return (deleted, firstFailure)
        }
    }
}
