import AutomationRuntime
import Foundation

/// FIFO admission for whole hook phases: one active phase plus a bounded queue.
/// Overload fails fast with `.busy` instead of growing an unbounded backlog.
actor HTTPPluginPhaseAdmission {
    private struct Waiter {
        let id: UUID
        let continuation: CheckedContinuation<Void, Error>
    }

    private let maximumWaiting: Int
    private var isActive = false
    private var waiters: [Waiter] = []

    init(maximumWaiting: Int = 8) {
        self.maximumWaiting = maximumWaiting
    }

    func acquire() async throws {
        if Task.isCancelled {
            throw JavaScriptExecutionError.cancelled
        }
        if !isActive {
            isActive = true
            return
        }
        guard waiters.count < maximumWaiting else { throw JavaScriptExecutionError.busy }
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                // Runs on the actor in the same turn as the append. Cancellation before registration
                // is seen here; later cancellation finds the waiter through cancelWaiter.
                if Task.isCancelled {
                    continuation.resume(throwing: JavaScriptExecutionError.cancelled)
                } else {
                    waiters.append(Waiter(id: id, continuation: continuation))
                }
            }
        } onCancel: {
            Task { await self.cancelWaiter(id) }
        }
    }

    /// Hands the permit to the oldest waiter, or frees it when nobody waits.
    func release() {
        if waiters.isEmpty {
            isActive = false
        } else {
            waiters.removeFirst().continuation.resume()
        }
    }

    private func cancelWaiter(_ id: UUID) {
        // Already granted or never queued: nothing to do. Removal guarantees a single resume.
        guard let index = waiters.firstIndex(where: { $0.id == id }) else { return }
        waiters.remove(at: index).continuation.resume(throwing: JavaScriptExecutionError.cancelled)
    }
}
