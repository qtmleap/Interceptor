//
//  AutomationController+GrantBackground.swift
//  Interceptor
//
//  The background time of a grant change, and what ends with it.
//

import Foundation
import os

/// Set once the background time of a grant change runs out. It cancels the workers, which ends their waits for a file
/// lock, and is asked again right before each publication.
final class GrantExpiration: Sendable {
    private struct State {
        var isExpired = false
        var cancellations: [@Sendable () -> Void] = []
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    func check() throws {
        if state.withLock({ $0.isExpired }) { throw CancellationError() }
    }

    /// Runs `cancel` on expiry, or at once when that has passed.
    func onExpiration(_ cancel: @escaping @Sendable () -> Void) {
        let isExpired = state.withLock { state in
            if !state.isExpired { state.cancellations.append(cancel) }
            return state.isExpired
        }
        if isExpired { cancel() }
    }

    func expire() {
        let cancellations = state.withLock { state in
            state.isExpired = true
            defer { state.cancellations = [] }
            return state.cancellations
        }
        cancellations.forEach { $0() }
    }

    /// `operation` in a task that expiry cancels, as does cancelling the caller.
    func run<T: Sendable>(_ operation: @escaping @Sendable () async throws -> T) async throws -> T {
        let worker = Task { try await operation() }
        onExpiration { worker.cancel() }
        return try await withTaskCancellationHandler { try await worker.value } onCancel: { worker.cancel() }
    }
}

/// Keeps the app running while a grant transaction holds the App Group lock. Ended once that transaction is over, ahead
/// of whatever only presents its result.
@MainActor
struct GrantBackground {
    let expiration = GrantExpiration()
    private let handle: BackgroundTaskHandle

    init(_ source: BackgroundTaskSource) {
        let expiration = expiration
        handle = BackgroundTaskHandle(source, name: "PluginGrantChange") { expiration.expire() }
    }

    func end() {
        handle.endOnce()
    }
}
