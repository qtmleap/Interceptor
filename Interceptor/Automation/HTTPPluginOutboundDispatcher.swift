import AutomationCore
import Foundation

/// A synchronous, bounded admission boundary. An overload never queues work behind the original traffic.
final class HTTPPluginOutboundDispatcher: @unchecked Sendable {
    typealias Observer = @Sendable (String, HTTPPluginOutboundOutcome) -> Void
    private struct Entry { var task: Task<Void, Never>? }
    private let lock = NSLock()
    private let transport: any HTTPPluginOutboundTransport
    private let observer: Observer?
    private let diagnostics: PluginDiagnosticsRecorder?
    private var entries: [UUID: Entry] = [:]
    private var invalidated = false
    private var pendingCallbacks = 0
    private var drainWaiters: [UUID: CheckedContinuation<Bool, Never>] = [:]
    private static let capacity = 4

    convenience init(transport: any HTTPPluginOutboundTransport = HTTPPluginDirectTransport(), observer: Observer? = nil) {
        self.init(transport: transport, observer: observer, diagnostics: nil)
    }

    /// No defaults, so a trailing closure can only ever be the observer of the initializer above.
    init(transport: any HTTPPluginOutboundTransport, observer: Observer?, diagnostics: PluginDiagnosticsRecorder?) {
        self.transport = transport
        self.observer = observer
        self.diagnostics = diagnostics
    }

    var isActive: Bool { lock.withLock { !invalidated } }

    /// Reserves slots before creating tasks; suspended DNS/TLS work can never create an unbounded mailbox.
    /// `isPermitted` is the synchronous part of the authorization, asked where the bytes leave.
    @discardableResult
    func submit(_ intents: [PluginOutboundIntent], isPermitted: @escaping @Sendable () -> Bool = { true },
                isAuthorized: @escaping @Sendable () async -> Bool) -> Int
    {
        var admitted = 0
        for intent in intents {
            let decision: (id: UUID?, notify: Bool) = lock.withLock {
                // No new callbacks after shutdown can extend an already completed drain. A cancelled caller's work is discarded.
                guard !invalidated, !Task.isCancelled else { return (nil, false) }
                guard entries.count < Self.capacity else {
                    pendingCallbacks += 1
                    return (nil, true)
                }
                let id = UUID()
                entries[id] = Entry()
                return (id, false)
            }
            guard let id = decision.id else {
                if decision.notify {
                    diagnostics?(PluginDiagnosticSubject(host: intent.endpoint.host, pluginID: nil), .rejectedBusy)
                    observer?(intent.binding, .rejected)
                    callbackFinished()
                }
                continue
            }
            admitted += 1
            let task = Task { [self] in
                let authorization: @Sendable () async -> Bool = { [self] in
                    guard !Task.isCancelled, isLive(id), await isAuthorized() else { return false }
                    return !Task.isCancelled && isLive(id)
                }
                let outcome: HTTPPluginOutboundOutcome
                if await authorization() {
                    outcome = await transport.perform(
                        HTTPPluginOutboundRequest(host: intent.endpoint.host, path: intent.endpoint.path, headers: intent.headers,
                                                  isPermitted: isPermitted),
                        isAuthorized: authorization,
                    )
                } else {
                    outcome = Task.isCancelled || !isLive(id) ? .cancelled : .rejected
                }
                record(outcome, host: intent.endpoint.host, id: id)
                finish(id, binding: intent.binding, outcome: outcome)
            }
            let retained = lock.withLock {
                // The task can finish, or shutdown can run, before this installation.
                guard !invalidated, entries[id] != nil else { return false }
                entries[id]?.task = task
                return true
            }
            if !retained { task.cancel() }
        }
        return admitted
    }

    /// Permanent invalidation also covers tasks whose reserved slot has not installed its Task yet.
    func shutdown() {
        let tasks = lock.withLock {
            invalidated = true
            let tasks = entries.values.compactMap(\.task)
            return tasks
        }
        for task in tasks { task.cancel() }
    }

    private func isLive(_ id: UUID) -> Bool { lock.withLock { !invalidated && entries[id] != nil } }

    /// Only failures are kept, and never for work a shutdown cancelled.
    private func record(_ outcome: HTTPPluginOutboundOutcome, host: String, id: UUID) {
        guard isLive(id) else { return }
        let failure: PluginExecutionOutcome
        switch outcome {
            case .cancelled: return
            case let .response(status) where status < 400: return
            case .timedOut: failure = .timedOut
            case .response, .rejected, .failed, .tooLarge: failure = .failed
        }
        diagnostics?(PluginDiagnosticSubject(host: host, pluginID: nil), failure)
    }

    private func finish(_ id: UUID, binding: String, outcome: HTTPPluginOutboundOutcome) {
        let cancelled = lock.withLock {
            entries.removeValue(forKey: id)
            pendingCallbacks += 1
            return invalidated
        }
        observer?(binding, cancelled ? .cancelled : outcome)
        callbackFinished()
    }

    /// Bounded cleanup proof: cancellation alone does not mean the Task or its observer finished.
    /// Call after shutdown. A timeout/cancelled waiter is never evidence of a completed drain.
    func waitUntilStopped(timeoutNanoseconds: UInt64 = 4_000_000_000) async -> Bool {
        guard lock.withLock({ invalidated }) else { return false }
        return await withTaskGroup(of: Bool.self) { group in
            group.addTask { await self.waitForDrain() }
            group.addTask {
                do { try await Task.sleep(nanoseconds: min(timeoutNanoseconds, 4_000_000_000)) }
                catch { return false }
                return false
            }
            let result = await group.next() ?? false
            group.cancelAll()
            return result
        }
    }

    private func waitForDrain() async -> Bool {
        let id = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let immediate: Bool? = lock.withLock {
                    if Task.isCancelled { return false }
                    if entries.isEmpty, pendingCallbacks == 0 { return true }
                    drainWaiters[id] = continuation
                    return nil
                }
                if let immediate { continuation.resume(returning: immediate) }
            }
        } onCancel: {
            let waiter = self.lock.withLock { self.drainWaiters.removeValue(forKey: id) }
            waiter?.resume(returning: false)
        }
    }

    private func callbackFinished() {
        let waiters: [CheckedContinuation<Bool, Never>] = lock.withLock {
            pendingCallbacks -= 1
            guard invalidated, entries.isEmpty, pendingCallbacks == 0 else { return [] }
            let waiters = Array(drainWaiters.values)
            drainWaiters.removeAll()
            return waiters
        }
        for waiter in waiters { waiter.resume(returning: true) }
    }
}
