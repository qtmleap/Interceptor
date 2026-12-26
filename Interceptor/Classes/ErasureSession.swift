//
//  ErasureSession.swift
//  Interceptor
//
//  The background time of an erasure.
//

import Foundation
import Mudmouth
import os

/// The one background task of an erasure, held from ahead of its first deletion until its last has ended. What takes
/// an App Group lock is one of `steps`, so the task is given back only once those under way have unwound.
@MainActor
final class ErasureSession {
    /// What may wait for an App Group lock, given what says when to give that wait up without changing anything.
    typealias CancellableWork = @Sendable (_ shouldCancel: @escaping @Sendable () -> Bool) throws -> Void

    nonisolated let steps = ExpiringSteps()
    /// Sampled on the main actor, as the time left can only be asked there.
    private nonisolated let remaining: OSAllocatedUnfairLock<TimeInterval>
    private let backgroundTask: BackgroundTaskHandle
    private let sampler: Task<Void, Never>

    init(_ source: BackgroundTaskSource) {
        let steps = steps
        backgroundTask = BackgroundTaskHandle(source, name: "DataErasure") {
            steps.expire()
            steps.waitUntilIdle()
        }
        let remaining = OSAllocatedUnfairLock(initialState: source.remainingTime())
        self.remaining = remaining
        sampler = Task {
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(250))
                let time = source.remainingTime()
                remaining.withLock { $0 = time }
            }
        }
    }

    nonisolated var remainingTime: TimeInterval {
        remaining.withLock { $0 }
    }

    /// No further change may begin: expired, or less than `HistoryEraser.backgroundTimeMargin` is left.
    nonisolated var isOutOfTime: Bool {
        steps.isExpired || remainingTime < HistoryEraser.backgroundTimeMargin
    }

    /// `work`, which may hold an App Group lock, on the calling thread, which is not the main one, as one of `steps`.
    /// Throws `HistoryEraser.Interrupted` instead of running it once expired, or when it gives up its wait for the lock.
    nonisolated func step(_ work: () throws -> Void) throws {
        guard steps.enter() else { throw HistoryEraser.Interrupted() }
        defer { steps.leave() }
        do {
            try work()
        } catch SharedStoreLockError.cancelled {
            throw HistoryEraser.Interrupted()
        }
    }

    /// `step` off the main actor, not begun once `isOutOfTime`, which `work` also gives up its wait for the lock on.
    nonisolated func run(_ work: @escaping CancellableWork) async throws {
        try await Task.detached(priority: .userInitiated) { [self] in
            guard !isOutOfTime else { throw HistoryEraser.Interrupted() }
            try step { try work { self.isOutOfTime } }
        }.value
    }

    func end() {
        sampler.cancel()
        backgroundTask.endOnce()
    }
}
