import Foundation
import Mudmouth
import os

/// The shutdown of the proxy of one run. It runs at most once; asking again gives the same task to wait for.
private final class ProxyShutdown: Sendable {
    private let requested = OSAllocatedUnfairLock<Task<Void, Never>?>(initialState: nil)
    private let cancel: @Sendable () -> Void
    private let action: @Sendable () async -> Void

    init(cancel: @escaping @Sendable () -> Void, stop action: @escaping @Sendable () async -> Void) {
        self.cancel = cancel
        self.action = action
    }

    /// The proxy is invalidated before this returns; the task also closes and drains what it had.
    @discardableResult
    func request() -> Task<Void, Never> {
        cancel()
        return requested.withLock { [action] task in
            if let task { return task }
            let new = Task { await action() }
            task = new
            return new
        }
    }
}

/// Serializes tunnel start/stop work and owns start-ticket validity.
///
/// A ticket is issued synchronously, before any suspension, so a later stop or newer start
/// invalidates it immediately. Global operations run strictly in invocation order on a tail
/// task chain; there is no check-then-await window between them. Registered shutdown actions
/// are always invoked outside the lock. Those of the proxy are asked for at once, but waited for on the chain.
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
    private var proxy: ProxyShutdown?
    private var tail: Task<Void, Never>?
    /// The starts that a stop has yet to cancel.
    private var starts: [Task<Void, Error>] = []
    /// The deadlines of the `stopTunnel` calls that are still waiting.
    private var waitingStops: [UUID: ContinuousClock.Instant] = [:]
    /// Left by the last of them, for a cleanup that outlives it. Cleared by a start made after it, once that one runs.
    private var lastStopDeadline: ContinuousClock.Instant?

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

    /// Starts the proxy of the run of `ticket`, then submits its network settings, unless the run was stopped, replaced
    /// or cancelled, or consent was withdrawn, before the submission was admitted. Throws instead of submitting then.
    /// One overtaken after that throws too, for the caller to clear what it submitted; being part of the start, it is
    /// over before the cleanup of a stop, or a newer start, begins.
    func startProxyThenSubmitSettings(
        _ ticket: UUID, run: MITMRunHandle, isolation _: isolated (any Actor)? = #isolation,
        requireConsent: () throws -> Void, startProxy: () async throws -> Void, submitSettings: () async throws -> Void,
    ) async throws {
        try await startProxy()
        try admitSettingsSubmission(ticket, run: run, requireConsent: requireConsent)
        try await submitSettings()
        guard isCurrent(ticket), !run.isCancelled else { throw CancellationError() }
    }

    /// The last gate before the settings are submitted. Consent is read first, and then the ticket under the lock that a
    /// stop or a newer start invalidates it with, so that one arriving while consent is read is seen. Not read under the
    /// lock, which is not recursive and runs no foreign code.
    private func admitSettingsSubmission(_ ticket: UUID, run: MITMRunHandle, requireConsent: () throws -> Void) throws {
        try requireConsent()
        lock.lock(); defer { lock.unlock() }
        guard current == ticket, !run.isCancelled else { throw CancellationError() }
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
        let stopping = proxy
        current = ticket
        shutdown = nil
        proxy = nil
        let previous = tail
        let task = Task<Void, Error> {
            await previous?.value
            // The proxy of the replaced run is down before this one can start its own.
            await stopping?.request().value
            self.expireStopDeadline(for: ticket)
            try await operation(ticket)
        }
        starts.append(task)
        tail = Task { _ = await task.result }
        lock.unlock()
        old?()
        stopping?.request()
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

    /// Registers how to take down the proxy of the run of `ticket`: a stop or a newer start then asks for that at once,
    /// whatever the run is still suspended in. `cancel` runs before that stop or start returns, so it must not block.
    /// `false`: the ticket is stale, and the caller has to stop its proxy.
    @discardableResult
    func attachProxy(_ ticket: UUID, cancel: @escaping @Sendable () -> Void = {},
                     stop action: @escaping @Sendable () async -> Void) -> Bool
    {
        lock.lock(); defer { lock.unlock() }
        guard current == ticket else { return false }
        proxy = ProxyShutdown(cancel: cancel, stop: action)
        return true
    }

    /// The handle of a proxy run, registered before that run is started, so that no part of its start is out of reach.
    @discardableResult
    func attachProxy(_ ticket: UUID, run: MITMRunHandle) -> Bool {
        attachProxy(ticket, cancel: { run.cancel() }, stop: { await run.stop() })
    }

    /// Invalidates `ticket` only if it is still current (failed-start cleanup). The failed start stops its proxy itself.
    func invalidate(_ ticket: UUID) {
        lock.lock()
        let old: (@Sendable () -> Void)?
        if current == ticket { old = shutdown; current = nil; shutdown = nil; proxy = nil } else { old = nil }
        lock.unlock()
        old?()
    }

    /// Synchronously invalidates and cancels the starts, then enqueues `cleanup` after all earlier operations.
    /// With `expected`, a stale ticket is ignored and nil is returned without enqueuing.
    func stop(expected: UUID? = nil, cleanup: @escaping @Sendable () async -> Void) -> Task<Void, Never>? {
        enqueueStop(expected: expected, waiting: nil, cleanup: cleanup)?.task
    }

    /// `stop` for `stopTunnel`: returns by `deadline` at the latest, whatever the operations ahead are stuck in. Those and
    /// `cleanup` stay in order on the chain, so that a later start still waits for them. `true` when `cleanup` ended in time.
    @discardableResult
    func stopAndWait(until deadline: ContinuousClock.Instant, flushDiagnostics: (Duration) -> Void,
                     cleanup: @escaping @Sendable () async -> Void) async -> Bool
    {
        let id = UUID()
        // Never nil without an expected ticket.
        guard let stop = enqueueStop(expected: nil, waiting: (id, deadline), cleanup: cleanup) else { return false }
        defer { retireStop(id) }
        if let previous = stop.previous, await !Self.finishes(by: deadline - Self.flushReserve, { await previous.value }) {
            // The cleanup cannot begin in time, but what was recorded so far is still written, within the deadline of this
            // stop: a later one may have more time.
            flushDiagnostics(Self.budget(Self.diagnosticsFlushTimeout, until: deadline))
            return false
        }
        return await Self.finishes(by: deadline) { await stop.task.value }
    }

    /// What a cleanup stage may take: `limit`, but no more than is left until the deadline of a stop, less `reserve`.
    func budget(_ limit: Duration, reserving reserve: Duration = .zero) -> Duration {
        guard let deadline = currentStopDeadline else { return limit }
        return Self.budget(limit, until: deadline, reserving: reserve)
    }

    private static func budget(_ limit: Duration, until deadline: ContinuousClock.Instant,
                               reserving reserve: Duration = .zero) -> Duration
    {
        max(.zero, min(limit, ContinuousClock.now.duration(to: deadline) - reserve))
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

    /// The cleanups are shared, so the stop that has to be over first bounds them.
    private var currentStopDeadline: ContinuousClock.Instant? {
        lock.lock(); defer { lock.unlock() }
        return waitingStops.values.min() ?? lastStopDeadline
    }

    /// A stop that has returned no longer shortens the cleanups for one that still waits.
    private func retireStop(_ id: UUID) {
        lock.lock(); defer { lock.unlock() }
        guard let deadline = waitingStops.removeValue(forKey: id) else { return }
        if waitingStops.isEmpty { lastStopDeadline = deadline }
    }

    /// A start that a stop has not overtaken runs after that stop's cleanup, so no earlier deadline applies to it.
    private func expireStopDeadline(for ticket: UUID) {
        lock.lock(); defer { lock.unlock() }
        if current == ticket { waitingStops = [:]; lastStopDeadline = nil }
    }

    private func enqueueStop(expected: UUID?, waiting: (id: UUID, deadline: ContinuousClock.Instant)?,
                             cleanup: @escaping @Sendable () async -> Void)
        -> (previous: Task<Void, Never>?, task: Task<Void, Never>)?
    {
        lock.lock()
        if let expected, current != expected {
            lock.unlock()
            return nil
        }
        let old = shutdown
        let stopping = proxy
        current = nil
        shutdown = nil
        proxy = nil
        if let waiting { waitingStops[waiting.id] = waiting.deadline }
        let cancelled = starts
        starts = []
        let previous = tail
        let task = Task<Void, Never> {
            await previous?.value
            await cleanup()
            // After the cleanup, so that a proxy that hangs cannot keep it from running; before the next operation,
            // so that this request cannot reach the proxy of a later run.
            await stopping?.request().value
        }
        tail = task
        lock.unlock()
        cancelled.forEach { $0.cancel() }
        old?()
        stopping?.request()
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
