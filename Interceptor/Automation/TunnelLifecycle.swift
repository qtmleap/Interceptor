import Foundation
import os

/// Serializes tunnel start/stop work and owns start-ticket validity.
///
/// A ticket is issued synchronously, before any suspension, so a later stop or newer start
/// invalidates it immediately. Global operations run strictly in invocation order on a tail
/// task chain; there is no check-then-await window between them. Registered shutdown actions
/// are always invoked outside the lock.
///
/// Shutdown budget: the app's `VPNStopWaiter` watches a stop for about 9.5 s. One deadline, taken as the stop arrives,
/// therefore bounds everything it waits for, both the operations ahead of it and the stages of its cleanup.
final class TunnelLifecycle: @unchecked Sendable {
    static let stopBudget = Duration.milliseconds(6_500)
    static let pluginDrainTimeout = Duration.seconds(3)
    static let diagnosticsFlushTimeout = Duration.milliseconds(1_500)
    /// Kept back from the earlier stages, so that the diagnostics are written even when those use up the rest.
    static let flushReserve = Duration.milliseconds(500)

    private let lock = NSLock()
    private var current: UUID?
    private var shutdown: (@Sendable () -> Void)?
    private var tail: Task<Void, Never>?
    /// The starts that a stop has yet to cancel.
    private var starts: [Task<Void, Error>] = []
    /// When the latest `stopTunnel` has to be over. Cleared by a start made after it, once that one runs.
    private var stopDeadline: ContinuousClock.Instant?

    func isCurrent(_ ticket: UUID) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return current == ticket
    }

    /// Synchronous installation and invalidation cannot pass one another.
    /// The action must not call back into this coordinator or suspend.
    func installIfCurrent(_ ticket: UUID, _ action: () -> Void) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard current == ticket else { return false }
        action()
        return true
    }

    struct Start: Sendable {
        let ticket: UUID
        let task: Task<Void, Error>
    }

    /// Ticket admission and queue insertion share one lock: a stop cannot be
    /// reordered between them, even when framework callbacks use different threads.
    func start(_ operation: @escaping @Sendable (UUID) async throws -> Void) -> Start {
        let ticket = UUID()
        lock.lock()
        let old = shutdown
        current = ticket
        shutdown = nil
        let previous = tail
        let task = Task<Void, Error> {
            await previous?.value
            self.expireStopDeadline(for: ticket)
            try await operation(ticket)
        }
        starts.append(task)
        tail = Task { _ = await task.result }
        lock.unlock()
        old?()
        return Start(ticket: ticket, task: task)
    }

    /// Registers the processor shutdown for the ticket only if it is still current.
    /// A stale ticket runs `shutdown` immediately and returns false.
    @discardableResult
    func attach(_ ticket: UUID, shutdown action: (@Sendable () -> Void)?) -> Bool {
        lock.lock()
        let valid = current == ticket
        if valid { shutdown = action }
        lock.unlock()
        if !valid { action?() }
        return valid
    }

    /// Invalidates `ticket` only if it is still current (failed-start cleanup).
    func invalidate(_ ticket: UUID) {
        lock.lock()
        let old: (@Sendable () -> Void)?
        if current == ticket { old = shutdown; current = nil; shutdown = nil } else { old = nil }
        lock.unlock()
        old?()
    }

    /// Synchronously invalidates and cancels the starts, then enqueues `cleanup` after all earlier operations.
    /// With `expected`, a stale ticket is ignored and nil is returned without enqueuing.
    func stop(expected: UUID? = nil, cleanup: @escaping @Sendable () async -> Void) -> Task<Void, Never>? {
        enqueueStop(expected: expected, deadline: nil, cleanup: cleanup)?.task
    }

    /// `stop` for `stopTunnel`: returns by `deadline` at the latest, whatever the operations ahead are stuck in. Those and
    /// `cleanup` stay in order on the chain, so that a later start still waits for them. `true` when `cleanup` ended in time.
    @discardableResult
    func stopAndWait(until deadline: ContinuousClock.Instant, flushDiagnostics: (Duration) -> Void,
                     cleanup: @escaping @Sendable () async -> Void) async -> Bool
    {
        // Never nil without an expected ticket.
        guard let stop = enqueueStop(expected: nil, deadline: deadline, cleanup: cleanup) else { return false }
        if let previous = stop.previous, await !Self.finishes(by: deadline - Self.flushReserve, { await previous.value }) {
            // The cleanup cannot begin in time, but what was recorded so far is still written.
            flushDiagnostics(budget(Self.diagnosticsFlushTimeout))
            return false
        }
        return await Self.finishes(by: deadline) { await stop.task.value }
    }

    /// What a cleanup stage may take: `limit`, but no more than is left until the deadline of a stop, less `reserve`.
    func budget(_ limit: Duration, reserving reserve: Duration = .zero) -> Duration {
        guard let deadline = currentStopDeadline else { return limit }
        return max(.zero, min(limit, ContinuousClock.now.duration(to: deadline) - reserve))
    }

    /// The stages of a tunnel cleanup. Each budget is taken as its stage begins, so that a stop which arrives during an
    /// earlier one shortens the later ones.
    func cleanUp(stopProxy: @escaping @Sendable () async -> Void,
                 drainPlugins: (TimeInterval) async -> Bool,
                 flushDiagnostics: (Duration) -> Void) async -> Bool
    {
        // The proxy waits for its records by a timeout of its own, so a stop can only go on without it.
        let proxy = Task { await stopProxy() }
        if let deadline = currentStopDeadline {
            _ = await Self.finishes(by: deadline - Self.flushReserve) { await proxy.value }
        } else {
            await proxy.value
        }
        let drained = await drainPlugins(budget(Self.pluginDrainTimeout, reserving: Self.flushReserve) / .seconds(1))
        flushDiagnostics(budget(Self.diagnosticsFlushTimeout))
        // The next operation on the chain still begins only once the proxy is down.
        await proxy.value
        return drained
    }

    private var currentStopDeadline: ContinuousClock.Instant? {
        lock.lock(); defer { lock.unlock() }
        return stopDeadline
    }

    /// A start that a stop has not overtaken runs after that stop is over, so its deadline no longer applies.
    private func expireStopDeadline(for ticket: UUID) {
        lock.lock(); defer { lock.unlock() }
        if current == ticket { stopDeadline = nil }
    }

    private func enqueueStop(expected: UUID?, deadline: ContinuousClock.Instant?,
                             cleanup: @escaping @Sendable () async -> Void)
        -> (previous: Task<Void, Never>?, task: Task<Void, Never>)?
    {
        lock.lock()
        if let expected, current != expected {
            lock.unlock()
            return nil
        }
        let old = shutdown
        current = nil
        shutdown = nil
        if let deadline { stopDeadline = deadline }
        let cancelled = starts
        starts = []
        let previous = tail
        let task = Task<Void, Never> {
            await previous?.value
            await cleanup()
        }
        tail = task
        lock.unlock()
        cancelled.forEach { $0.cancel() }
        old?()
        return (previous, task)
    }

    /// `true` when `operation` ended by `deadline`. It is not cancelled: after the deadline it goes on unwaited.
    private static func finishes(by deadline: ContinuousClock.Instant,
                                 _ operation: @escaping @Sendable () async -> Void) async -> Bool
    {
        let isResumed = OSAllocatedUnfairLock(initialState: false)
        return await withCheckedContinuation { continuation in
            let resume: @Sendable (Bool) -> Void = { finished in
                let wasResumed = isResumed.withLock { value in
                    defer { value = true }
                    return value
                }
                if !wasResumed { continuation.resume(returning: finished) }
            }
            // Once cancelled, the operation has resumed already.
            let timer = Task {
                try? await Task.sleep(until: deadline, tolerance: .milliseconds(10), clock: .continuous)
                resume(false)
            }
            Task {
                await operation()
                resume(true)
                timer.cancel()
            }
        }
    }
}
