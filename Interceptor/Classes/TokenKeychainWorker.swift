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

/// The only way to the stored tokens. The Keychain blocks, so it is used off the main actor, one operation at a time, in
/// the order asked for. A write checks inside its operation that no deletion was asked for since what it stores was
/// found, so that it never brings a deleted token back.
@MainActor
final class TokenKeychainWorker {
    private let storage: any TokenStorage
    private let queue = DispatchQueue(label: "TokenKeychainWorker", qos: .userInitiated)
    /// Advanced by every deletion, when it is asked for and again as it ends, and when one left unfinished is settled, so
    /// that nothing found before or during one is stored or shown.
    private let deletions = OSAllocatedUnfairLock(initialState: 0)

    var deletionGeneration: Int {
        deletions.withLock { $0 }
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

    func read(_ hosts: [String], ledger: TokenDeletionLedger) async -> StoredTokenRead {
        await perform { [deletions] storage in
            Self.settleDeletions(in: storage, ledger: ledger, advancing: deletions)
            // A token deleted here must not come back from iCloud.
            return StoredTokenRead(hosts: hosts, deleted: ledger.deletedHosts, from: storage)
        }
    }

    /// `settleDeletions`, for a reader of the ledger that reads no token. Returns the hosts that could not be settled.
    @discardableResult
    func settleDeletions(ledger: TokenDeletionLedger) async -> Set<String> {
        await perform { [deletions] storage in
            Self.settleDeletions(in: storage, ledger: ledger, advancing: deletions)
            return ledger.pendingDeletions
        }
    }

    /// Operations run one at a time and a deletion withdraws its own intent, so what one finds was left by a process that
    /// stopped meanwhile. A token that cannot be read leaves its intent. A deletion established here advances
    /// `deletions`, as what is being read or scanned meanwhile may hold the deleted token.
    private nonisolated static func settleDeletions(
        in storage: any TokenStorage, ledger: TokenDeletionLedger, advancing deletions: OSAllocatedUnfairLock<Int>,
    ) {
        for host in ledger.pendingDeletions {
            do {
                if try storage.token(forHost: host) == nil {
                    if ledger.noteDeleted(host) { deletions.withLock { $0 += 1 } }
                } else {
                    // Still stored, so it was not deleted.
                    ledger.withdrawIntent(host)
                }
            } catch {
                SwiftyLogger.error("Failed to read the token of \(host): \(error)")
            }
        }
    }

    /// Copies tokens synced by an old version to this device, without deleting the cloud/other-device copy.
    func migrate(_ legacy: [String: AccessToken], after generation: Int, ledger: TokenDeletionLedger) async {
        await perform { [deletions] storage in
            for (host, token) in legacy {
                guard deletions.withLock({ $0 }) == generation, CaptureAuthorization.isGranted(in: ledger.defaults) else { return }
                guard !ledger.deletedHosts.contains(host) else { continue }
                // A token stored since the read is newer than the synced one.
                do {
                    if try storage.token(forHost: host) == nil { try storage.setToken(token, forHost: host) }
                } catch {
                    SwiftyLogger.error("Failed to copy the synced token of \(host): \(error)")
                }
            }
        }
    }

    /// Stores what a scan found. Returns the hosts dealt with, and why it stopped if a write failed.
    func store(
        _ results: [TokenRecordScanner.Result], after generation: Int, ledger: TokenDeletionLedger,
    ) async -> (handled: Set<String>, failure: (any Error)?) {
        await perform { [deletions] storage in
            var handled: Set<String> = []
            for result in results {
                guard deletions.withLock({ $0 }) == generation, CaptureAuthorization.isGranted(in: ledger.defaults) else { break }
                // Not settled yet, so it is looked at again.
                guard !ledger.pendingDeletions.contains(result.host) else { continue }
                // The scan left out what was deleted, whenever the clock says it was captured. Asked again before storing.
                if let token = result.match?.token, !ledger.isDeleted(token, forHost: result.host),
                   (try? storage.token(forHost: result.host)) != token
                {
                    do { try storage.setToken(token, forHost: result.host) } catch { return (handled, error) }
                }
                handled.insert(result.host)
            }
            return (handled, nil)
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
                let remembered = ledger.deletedDigests
                // Before the token goes. One that cannot be read is deleted all the same.
                let stored = try? storage.token(forHost: host)
                ledger.rememberDeleted([stored, shown.first { $0.host == host }].compactMap(\.self), forHost: host)
                let wasPending = ledger.pendingDeletions.contains(host)
                do {
                    try ledger.recordIntent(host)
                } catch {
                    ledger.deletedDigests = remembered
                    firstFailure = firstFailure ?? error
                    continue
                }
                do {
                    try storage.deleteToken(forHost: host)
                } catch {
                    // It is still stored, so it is not a deleted one.
                    ledger.deletedDigests = remembered
                    if !wasPending { ledger.withdrawIntent(host) }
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
