import AutomationCore
import AutomationRuntime
import Foundation
import Mudmouth
import MudmouthHTTPHooks
import os

/// Immutable connection-time grants. A generation change invalidates all work admitted by this instance.
final class HTTPPluginProcessor: HTTPPluginProcessing, Sendable {
    enum Failure: Error, Equatable { case revoked, invalidResult }
    private let store: PluginActivationStore
    private let snapshot: PluginActivationSnapshot
    private let executor = JavaScriptExecutor()
    // The single executor rejects overlapping runs, so whole phases are admitted one at a time.
    private let admission = HTTPPluginPhaseAdmission()
    private let hasCaptureConsent: @Sendable () -> Bool
    /// Cleared by `shutdown`, or once the grants are seen to differ from `snapshot`, for the checks that cannot suspend.
    private let isOpen: OSAllocatedUnfairLock<Bool>
    private let revocations: HTTPPluginRevocationLedger
    /// Changes with every revocation and grant publication; `nil` while a publication is under way.
    private let revocationStamp: @Sendable () -> String?
    private let outbound: HTTPPluginOutboundDispatcher
    private let outboundTransport: any HTTPPluginOutboundTransport
    private let fetchExecutor = JavaScriptFetchExecutor()
    private let fetchDispatcher: HTTPPluginFetchDispatcher
    static let bodyLimit = 24 * 1024

    init(store: PluginActivationStore, snapshot: PluginActivationSnapshot,
         hasCaptureConsent: @escaping @Sendable () -> Bool = { CaptureAuthorization.isGranted },
         outboundTransport: any HTTPPluginOutboundTransport = HTTPPluginDirectTransport(),
         outboundObserver: HTTPPluginOutboundDispatcher.Observer? = nil,
         fetchObserver: HTTPPluginFetchDispatcher.Observer? = nil,
         isRevocationPending: @escaping @Sendable (String) -> Bool = { _ in false },
         // Takes the place of `isRevocationPending`, which cannot tell a revocation from a list that cannot be read.
         revocationStatus: (@Sendable (String) -> PendingRevocationStatus)? = nil,
         revocationStamp: @escaping @Sendable () -> String? = { "" },
         diagnostics: PluginDiagnosticsRecorder? = nil)
    {
        self.store = store
        self.snapshot = snapshot
        self.hasCaptureConsent = hasCaptureConsent
        let isOpen = OSAllocatedUnfairLock(initialState: true)
        self.isOpen = isOpen
        let transport = outboundTransport.gated { isOpen.withLock { $0 } && hasCaptureConsent() }
        self.outboundTransport = transport
        revocations = HTTPPluginRevocationLedger(
            status: revocationStatus ?? { isRevocationPending($0) ? .confirmedRevoked : .allowed },
        )
        self.revocationStamp = revocationStamp
        outbound = HTTPPluginOutboundDispatcher(transport: transport, observer: outboundObserver, diagnostics: diagnostics)
        fetchDispatcher = HTTPPluginFetchDispatcher(observer: fetchObserver, diagnostics: diagnostics)
    }

    func matches(_ request: HTTPPluginRequest) -> Bool {
        snapshot.revisions.contains { revision in
            // Status is unknown until response enter. Preserve those candidates for the response.
            revision.package.manifest.matches.contains { match in
                guard match.hosts.contains(request.host), match.methods?.contains(request.method) != false else { return false }
                switch match.path {
                    case let .exact(path)?: return request.path == path
                    case let .prefix(path)?: return request.path.hasPrefix(path)
                    case nil: return true
                }
            }
        }
    }

    func isAuthorized() async -> Bool {
        guard isAdmitting else { return false }
        let current = try? await store.snapshot()
        // A generation never comes back, so a different one also settles it for the transport. An unreadable store does
        // not: it refuses this check alone.
        if let current, current != snapshot {
            isOpen.withLock { $0 = false }
        }
        // Read again: consent can be withdrawn, or the processor shut down, while the store was busy.
        return current == snapshot && isAdmitting
    }

    private var isAdmitting: Bool {
        outbound.isActive && fetchDispatcher.isActive && hasCaptureConsent()
    }

    /// The recheck for work already admitted for these revisions. A revocation the app could not write to the grants
    /// leaves the generation unchanged, so the pending list is read as well, on both sides of the suspension. Work also
    /// ends once that list could not be read at any time since `epoch`.
    private func isAuthorized(_ revisionIDs: Set<String>, since epoch: UInt64) async -> Bool {
        guard !revisionIDs.contains(where: revocations.isBlocked), revocations.isCurrent(epoch) else { return false }
        let authorized = await isAuthorized()
        return authorized && !revisionIDs.contains(where: revocations.isBlocked) && revocations.isCurrent(epoch)
    }

    /// Whether to leave a revision out of a phase as revoked. Throws once that cannot be told, which discards the phase.
    private func isLeftOut(_ revisionID: String, since epoch: UInt64) throws -> Bool {
        let isBlocked = revocations.isBlocked(revisionID)
        guard revocations.isCurrent(epoch) else { throw Failure.revoked }
        return isBlocked
    }

    /// The synchronous part of `isAuthorized(_:since:)`, asked where the bytes leave. Take it before the asynchronous
    /// checks that precede a send: a revocation published after them then changes the stamp. Without a stamp, while grants
    /// are being published, the permit never allows: the grants read for it may still be the old ones.
    private func permit(for revisionIDs: Set<String>, since epoch: UInt64) -> @Sendable () -> Bool {
        guard let stamp = revocationStamp() else { return { false } }
        return { [revocations, revocationStamp] in
            revocationStamp() == stamp && revocations.allows(revisionIDs, since: epoch)
        }
    }

    /// Each intent rechecks its own revision, and those it derives from, until its bytes leave.
    private func submit(_ intents: [AttributedIntent], since epoch: UInt64) {
        for item in intents {
            let revisions = item.revisions
            let isPermitted = permit(for: revisions, since: epoch)
            outbound.submit([item.intent], isPermitted: isPermitted) { [self] in await isAuthorized(revisions, since: epoch) }
        }
    }

    /// Synchronous so tunnel shutdown/revocation cannot leave a window for new outbound admission.
    func shutdown() {
        isOpen.withLock { $0 = false }
        outbound.shutdown()
        fetchDispatcher.shutdown()
        fetchExecutor.cancel()
        executor.cancel()
    }

    /// Proves both the legacy outbound sends and the fetch run have drained. They are waited for together, so `timeout`
    /// bounds the whole wait; a tunnel stop counts it in its budget.
    func waitUntilStopped(timeout: TimeInterval = 3) async -> Bool {
        let nanoseconds = UInt64(max(0, timeout) * 1_000_000_000)
        async let outboundStopped = outbound.waitUntilStopped(timeoutNanoseconds: nanoseconds)
        async let fetchStopped = fetchDispatcher.waitUntilStopped(timeoutNanoseconds: nanoseconds)
        let stopped = await (outboundStopped, fetchStopped)
        return stopped.0 && stopped.1
    }

    /// Runs after the phase permit is released. One active run per processor; extras are rejected, not queued.
    /// Each revision's sends leave as soon as its own run succeeds, and its failure does not stop the others.
    /// `budget` is what the synchronous sends of the phase left of its actions, which the runs share.
    private func submitDeferred(_ runs: [DeferredRun], host: String, budget: Int, since epoch: UInt64) {
        let subjects = runs.map { PluginDiagnosticSubject(host: host, pluginID: $0.revisionID) }
        fetchDispatcher.submit(subjects: subjects) { [self] report in
            var failure: (any Error)?
            var remaining = budget
            for run in runs {
                // A confirmed revocation only leaves its run out. A list that could not be read fails it, in `evaluate`.
                if revocations.isBlocked(run.revisionID), revocations.isCurrent(epoch) { continue }
                let subject = PluginDiagnosticSubject(host: host, pluginID: run.revisionID)
                do {
                    var intents: [AttributedIntent] = []
                    // The complete result is validated before any send; `evaluate` rechecks authorization last.
                    try await evaluate(run, since: epoch, intents: &intents)
                    try Task.checkCancellation()
                    // All of a run's sends or none of them; a run that does not fit spends nothing.
                    guard intents.count <= remaining else { throw Failure.invalidResult }
                    remaining -= intents.count
                    submit(intents, since: epoch)
                    report(subject, nil)
                } catch {
                    report(subject, error)
                    // Sees a changed grant generation, which is not recoverable, unlike one revision's own failure.
                    _ = await isAuthorized()
                    guard !Task.isCancelled, mayContinue else { throw error }
                    failure = failure ?? error
                }
            }
            try Task.checkCancellation()
            if let failure {
                throw failure
            }
        }
    }

    private func evaluate(_ run: DeferredRun, since epoch: UInt64, intents: inout [AttributedIntent]) async throws {
        try Task.checkCancellation()
        let executor = fetchExecutor, transport = outboundTransport
        let revisions: Set = [run.revisionID]
        guard await isAuthorized(revisions, since: epoch) else { throw Failure.revoked }
        let authorization: @Sendable () async -> Bool = { [self] in
            guard !Task.isCancelled else { return false }
            return await isAuthorized(revisions, since: epoch)
        }
        let manifest = run.manifest
        let output = try await withTaskCancellationHandler {
            try await executor.runV2(packageJSON: run.packageBytes, hook: run.hook, eventJSON: run.event,
                                     configJSON: run.config)
            { [self] request in
                let response = try await Self.fetch(request, manifest: manifest, via: transport,
                                                    isPermitted: permit(for: revisions, since: epoch),
                                                    isAuthorized: authorization)
                // Revoked while the request was in flight: the reply never reaches the plugin.
                guard await authorization() else { throw Failure.revoked }
                return response
            }
        } onCancel: { executor.cancel() }
        guard await isAuthorized(revisions, since: epoch) else { throw Failure.revoked }
        let fields = try Self.validate(output: output, manifest: run.manifest, revisionID: run.revisionID, intents: &intents)
        // response.leave cannot mutate: any mutation is an invalid result.
        guard fields["mutation"] == nil else { throw Failure.invalidResult }
    }

    func process(_ phase: HTTPPluginPhase, request: HTTPPluginRequest, response: HTTPPluginResponse?) async throws -> Data? {
        let result = try await processEnter(phase, request: request, response: response)
        // A leave phase has nothing left to discard it.
        result.onAccept?()
        return result.body
    }

    /// Leaves the side effects to `onAccept`, which the transport calls only once it has taken the result.
    func processEnter(_ phase: HTTPPluginPhase, request: HTTPPluginRequest,
                      response: HTTPPluginResponse?) async throws -> HTTPPluginEnterResult
    {
        // Before anything is read: what follows is discarded if the pending list cannot be read at any time from here.
        let epoch = revocations.epoch
        try await admission.acquire()
        // No await inside a defer: release explicitly on every path.
        let result: PhaseResult
        do {
            // A grant can race with cancellation; honor the cancellation, but never keep the permit.
            if Task.isCancelled {
                throw JavaScriptExecutionError.cancelled
            }
            result = try await processAdmitted(phase, request: request, response: response, since: epoch)
        } catch {
            await admission.release()
            throw error
        }
        await admission.release()
        // The complete phase, including every result and mutation, is validated before any send.
        // No networking is awaited while a phase or VM permit is held.
        guard !Task.isCancelled else { throw JavaScriptExecutionError.cancelled }
        let involved = result.contributors.union(result.intents.flatMap(\.revisions)).union(result.deferred.map(\.revisionID))
        // Taken before the asynchronous checks, so that whatever is recorded or published after them changes the stamp.
        let isPermitted = permit(for: involved, since: epoch)
        let authorized = await isAuthorized(result.contributors, since: epoch)
        // Cancelled during that wait: the phase is discarded, so none of its work may start.
        guard !Task.isCancelled else { throw JavaScriptExecutionError.cancelled }
        guard authorized else { throw Failure.revoked }
        // Asked again by the transport right before it applies the result, as a pending revocation changes no grant.
        let isStillAuthorized: @Sendable () async -> Bool = { [self] in await isAuthorized(involved, since: epoch) }
        // And then on its event loop, where nothing may wait or read a file.
        let isStillValid: @Sendable () -> Bool = { [self] in mayContinue && isPermitted() }
        guard !result.intents.isEmpty || !result.deferred.isEmpty else {
            return HTTPPluginEnterResult(body: result.body, isAuthorized: isStillAuthorized, isStillValid: isStillValid,
                                         onAccept: nil)
        }
        let host = request.host
        return HTTPPluginEnterResult(body: result.body, isAuthorized: isStillAuthorized, isStillValid: isStillValid,
                                     onAccept: { [self] in commit(result, host: host, since: epoch) })
    }

    /// Synchronous, and possibly late: an accepted phase is committed off the event loop, so a shutdown, a withdrawn
    /// consent or a revocation since it finished is honored here. The submitted work rechecks the grants itself.
    private func commit(_ result: PhaseResult, host: String, since epoch: UInt64) {
        guard mayContinue, revocations.isCurrent(epoch) else { return }
        // Already validated, so they do not wait on, or depend on, the deferred runs of other revisions.
        submit(result.intents.filter { !$0.revisions.contains(where: revocations.isBlocked) }, since: epoch)
        if !result.deferred.isEmpty {
            let budget = max(0, JavaScriptLimits.maxActions - result.intents.count)
            submitDeferred(result.deferred, host: host, budget: budget, since: epoch)
        }
    }

    /// `false` once nothing more may start: shut down, consent withdrawn or the grants seen to have changed.
    private var mayContinue: Bool {
        isOpen.withLock { $0 } && isAdmitting
    }

    private func processAdmitted(_ phase: HTTPPluginPhase, request: HTTPPluginRequest, response: HTTPPluginResponse?,
                                 since epoch: UInt64) async throws -> PhaseResult
    {
        guard await isAuthorized() else { throw Failure.revoked }
        guard let hook = JavaScriptHook(rawValue: phase.rawValue) else { throw Failure.invalidResult }
        let isResponse = phase == .responseEnter || phase == .responseLeave
        let isEnter = phase == .requestEnter || phase == .responseEnter
        let original = isResponse ? response?.body : request.body
        // Transport admits only complete eligible JSON messages. Retain the bounded/bodyless guard;
        // filtering below does not admit streaming or unsupported traffic to hooks.
        guard let original, !original.isEmpty, original.count <= Self.bodyLimit else { return PhaseResult() }
        var body = original
        var contributors: Set<String> = []
        var intents: [AttributedIntent] = []
        var deferred: [DeferredRun] = []
        for approved in snapshot.revisions {
            guard await isAuthorized() else { throw Failure.revoked }
            // A revocation the app could not write still takes effect.
            guard try !isLeftOut(approved.revisionID, since: epoch) else { continue }
            let package = approved.package, manifest = package.manifest
            guard manifest.matches.contains(where: {
                $0.matches(method: request.method, host: request.host, path: request.path, status: isResponse ? response?.status : nil)
            }) else { continue }
            let (eventBytes, config) = try Self.encode(manifest: manifest, phase: phase, request: request, response: response, body: body)
            let output: Data
            do {
                // Read-only probe keeps existing sync hooks/errors and phase admission unchanged.
                // A fetch attempt commits nothing; only that hook is replayed on the background VM.
                output = try await executor.runV2(packageJSON: package.bytes, hook: hook, eventJSON: eventBytes,
                                                  configJSON: config, detectAsync: phase == .responseLeave)
            } catch is JavaScriptAsyncRequired {
                deferred.append(DeferredRun(revisionID: approved.revisionID, manifest: manifest, packageBytes: package.bytes, hook: hook,
                                            event: eventBytes, config: config))
                continue
            }
            guard await isAuthorized() else { throw Failure.revoked }
            // Revoked while it ran: nothing it produced is used.
            guard try !isLeftOut(approved.revisionID, since: epoch) else { continue }
            let earlier = intents.count
            let fields = try Self.validate(output: output, manifest: manifest, revisionID: approved.revisionID, intents: &intents)
            // Its plugin read what the revisions before it wrote.
            for index in earlier ..< intents.count {
                intents[index].inputs = contributors
            }
            if let mutation = fields["mutation"] {
                guard isEnter, manifest.read.body == .json,
                      isResponse ? manifest.writeResponseBody : manifest.writeRequestBody,
                      let fields = mutation.objectValue, Set(fields.keys) == ["body"], let value = fields["body"]
                else {
                    throw Failure.invalidResult
                }
                let bytes = try value.data()
                guard bytes.count <= Self.bodyLimit else { throw Failure.invalidResult }
                body = bytes
                contributors.insert(approved.revisionID)
            }
        }
        // An earlier mutation cannot be taken back out of the body, so its revocation fails the phase.
        guard await isAuthorized(contributors, since: epoch) else { throw Failure.revoked }
        guard isEnter, !contributors.isEmpty else { return PhaseResult(intents: intents, deferred: deferred) }
        guard try JSONValue(parsing: body) != JSONValue(parsing: original) else {
            // Nothing to replace, but what is left to do may derive from what the contributors wrote.
            let hasWork = !intents.isEmpty || !deferred.isEmpty
            return PhaseResult(intents: intents, deferred: deferred, contributors: hasWork ? contributors : [])
        }
        return PhaseResult(body: body, intents: intents, contributors: contributors)
    }
}
