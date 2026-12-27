import os

/// Whether one request may still be written, asked synchronously where its bytes leave, as the asynchronous
/// authorization before it may be stale by then. Nothing here waits or reads a file.
final class HTTPPluginSendPermit: Sendable {
    private let isCancelled = OSAllocatedUnfairLock(initialState: false)
    private let isValid: @Sendable () -> Bool

    init(isValid: @escaping @Sendable () -> Bool) {
        self.isValid = isValid
    }

    /// Takes effect at once, also for a write that was queued on the event loop before this.
    func cancel() {
        isCancelled.withLock { $0 = true }
    }

    var wasCancelled: Bool {
        isCancelled.withLock { $0 }
    }

    /// The cancellation is read last, so that one arriving while `isValid` runs still counts.
    var allowsWrite: Bool {
        isValid() && !wasCancelled
    }
}

/// What a processor has learned from the pending list. A confirmed revocation is kept for good. A list that could not be
/// read only moves the epoch on, which discards what was admitted before and leaves the revision usable afterwards.
final class HTTPPluginRevocationLedger: Sendable {
    private struct State {
        var revoked = Set<String>()
        var epoch: UInt64 = 0
    }

    private let state = OSAllocatedUnfairLock(initialState: State())
    private let status: @Sendable (String) -> PendingRevocationStatus

    init(status: @escaping @Sendable (String) -> PendingRevocationStatus) {
        self.status = status
    }

    /// Taken when work is admitted, before anything is read for it.
    var epoch: UInt64 {
        state.withLock { $0.epoch }
    }

    func isCurrent(_ epoch: UInt64) -> Bool {
        self.epoch == epoch
    }

    /// Reads the pending list, so never on an event loop.
    func isBlocked(_ revisionID: String) -> Bool {
        switch status(revisionID) {
            case .allowed: return false
            case .confirmedRevoked: state.withLock { _ = $0.revoked.insert(revisionID) }
            case .temporarilyUnavailable: state.withLock { $0.epoch += 1 }
        }
        return true
    }

    /// Reads no file, for the transport's event loop.
    func allows(_ revisionIDs: Set<String>, since epoch: UInt64) -> Bool {
        state.withLock { $0.epoch == epoch && $0.revoked.isDisjoint(with: revisionIDs) }
    }
}
