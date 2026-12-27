import Foundation

/// Runs blocking `work` off the caller's actor. A detached task does not see its caller's cancellation, so it is passed
/// on here, which also ends a wait for a shared lock.
func detachedCancellable<T: Sendable>(_ work: @escaping @Sendable () throws -> T) async throws -> T {
    let worker = Task.detached(priority: .userInitiated, operation: work)
    return try await withTaskCancellationHandler { try await worker.value } onCancel: { worker.cancel() }
}
