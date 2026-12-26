//
//  AutomationController+GrantBackground.swift
//  Interceptor
//
//  The background time of a grant change, and what ends with it.
//

import Foundation
import os

/// Set once the background time of a grant change runs out. It cancels the workers, which ends their waits for a file
/// lock, keeps further ones from beginning, and is asked again right before each publication.
final class GrantExpiration: Sendable {
    /// The workers that may hold a file lock.
    let steps = ExpiringSteps()

    private struct State {
        var isExpired = false
        var cancellations: [@Sendable () -> Void] = []
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    var isExpired: Bool {
        steps.isExpired
    }

    func check() throws {
        if isExpired { throw CancellationError() }
    }

    /// `body` as one of `steps`. Throws instead of running it once expired.
    func step<T>(_ body: () throws -> T) throws -> T {
        guard steps.enter() else { throw CancellationError() }
        defer { steps.leave() }
        return try body()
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
        steps.expire()
        let cancellations = state.withLock { state in
            state.isExpired = true
            defer { state.cancellations = [] }
            return state.cancellations
        }
        cancellations.forEach { $0() }
    }

    /// `operation` as one of `steps`, in a task that expiry cancels, as does cancelling the caller.
    func run<T: Sendable>(_ operation: @escaping @Sendable () async throws -> T) async throws -> T {
        // Detached, so that the step is left without the main actor, which an expiration blocks while it waits.
        let worker = Task.detached(priority: Task.currentPriority) { [steps] in
            guard steps.enter() else { throw CancellationError() }
            defer { steps.leave() }
            return try await operation()
        }
        onExpiration { worker.cancel() }
        return try await withTaskCancellationHandler { try await worker.value } onCancel: { worker.cancel() }
    }
}

/// Keeps the app running while a grant transaction holds the App Group lock. Ended once that transaction is over, ahead
/// of whatever only presents its result, or when the time runs out, once its workers have let go of the lock.
@MainActor
struct GrantBackground {
    let expiration = GrantExpiration()
    private let handle: BackgroundTaskHandle

    init(_ source: BackgroundTaskSource) {
        let expiration = expiration
        handle = BackgroundTaskHandle(source, name: "PluginGrantChange") {
            expiration.expire()
            expiration.steps.waitUntilIdle()
        }
    }

    func end() {
        handle.endOnce()
    }
}

extension AutomationController {
    /// Reading again takes the locks too, so once the background time of a change ran out it waits for the next return.
    func refreshCatalog(after expiration: GrantExpiration) async {
        guard !expiration.isExpired else {
            isCatalogRefreshDeferred = true
            return
        }
        await refreshCatalog()
    }

    func runDeferredCatalogRefresh() async {
        guard isCatalogRefreshDeferred else { return }
        isCatalogRefreshDeferred = false
        // Kept for the next return when what it should show was not published.
        if await !refreshCatalog() { isCatalogRefreshDeferred = true }
    }
}
