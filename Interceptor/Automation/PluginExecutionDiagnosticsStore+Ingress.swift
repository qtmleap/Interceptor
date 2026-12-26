import Foundation
import os

/// Outcomes accepted by `record` and not yet taken in by the queue of the store. Bounded, so that stalled files cannot
/// make memory grow, and locked only for bookkeeping, so that submitting never waits for them.
struct PluginDiagnosticsIngress: Sendable {
    /// The one being taken in counts too.
    static let capacity = 64

    struct Submission: Sendable {
        let subject: PluginDiagnosticSubject
        let outcome: PluginExecutionOutcome
        let date: Date
        let arrival: PluginExecutionDiagnosticsStore.Arrival
    }

    private struct State: Sendable {
        var waiting: [Submission] = []
        var isTaken = false
        /// There is never more than one worker scheduled.
        var hasWorker = false

        var count: Int {
            waiting.count + (isTaken ? 1 : 0)
        }
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    var count: Int {
        state.withLock { $0.count }
    }

    /// Drops `submission` when full. Returns whether the caller has to start the worker.
    func submit(_ submission: Submission) -> Bool {
        state.withLock { state in
            guard state.count < Self.capacity else { return false }
            state.waiting.append(submission)
            guard !state.hasWorker else { return false }
            state.hasWorker = true
            return true
        }
    }

    /// The oldest one waiting, which counts until `finishTaken`.
    func take() -> Submission? {
        state.withLock { state in
            guard !state.waiting.isEmpty else { return nil }
            state.isTaken = true
            return state.waiting.removeFirst()
        }
    }

    func finishTaken() {
        state.withLock { $0.isTaken = false }
    }

    /// Retires the worker when nothing waits, in one step, so that nothing submitted meanwhile is left without one.
    func retireWorker() -> Bool {
        state.withLock { state in
            guard state.waiting.isEmpty else { return false }
            state.hasWorker = false
            return true
        }
    }

    func discardWaiting() {
        state.withLock { $0.waiting = [] }
    }
}
