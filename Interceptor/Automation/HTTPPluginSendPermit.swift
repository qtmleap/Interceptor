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
