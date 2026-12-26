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
    /// Cleared by `shutdown`, for the check the transport makes on its event loop.
    private let isOpen: OSAllocatedUnfairLock<Bool>
    private let isRevocationPending: @Sendable (String) -> Bool
    private let outbound: HTTPPluginOutboundDispatcher
    private let outboundTransport: any HTTPPluginOutboundTransport
    private let fetchExecutor = JavaScriptFetchExecutor()
    private let fetchDispatcher: HTTPPluginFetchDispatcher
    private static let bodyLimit = 24 * 1024

    private struct PhaseResult {
        var body: Data?
        var intents: [AttributedIntent] = []
        /// response.leave evaluations: built under the permit, run only after it is released.
        var deferred: [DeferredRun] = []
        /// Revisions whose mutation is part of `body`.
        var contributors: Set<String> = []
    }

    /// An outbound intent stays tied to the revision that asked for it, so a later revocation drops exactly that one.
    private struct AttributedIntent: Sendable {
        let revisionID: String
        let intent: PluginOutboundIntent
    }

    private struct DeferredRun: Sendable {
        let revisionID: String
        let manifest: PluginManifest
        let packageBytes: Data
        let hook: JavaScriptHook
        let event: Data
        let config: Data
    }

    init(store: PluginActivationStore, snapshot: PluginActivationSnapshot,
         hasCaptureConsent: @escaping @Sendable () -> Bool = { CaptureAuthorization.isGranted },
         outboundTransport: any HTTPPluginOutboundTransport = HTTPPluginDirectTransport(),
         outboundObserver: HTTPPluginOutboundDispatcher.Observer? = nil,
         fetchObserver: HTTPPluginFetchDispatcher.Observer? = nil,
         isRevocationPending: @escaping @Sendable (String) -> Bool = { _ in false },
         diagnostics: PluginDiagnosticsRecorder? = nil)
    {
        self.store = store
        self.snapshot = snapshot
        self.hasCaptureConsent = hasCaptureConsent
        let isOpen = OSAllocatedUnfairLock(initialState: true)
        self.isOpen = isOpen
        let transport = outboundTransport.gated { isOpen.withLock { $0 } && hasCaptureConsent() }
        self.outboundTransport = transport
        self.isRevocationPending = isRevocationPending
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
        let current = await store.isCurrent(admitted: snapshot)
        // Read again: consent can be withdrawn, or the processor shut down, while the store was busy.
        return current && isAdmitting
    }

    private var isAdmitting: Bool {
        outbound.isActive && fetchDispatcher.isActive && hasCaptureConsent()
    }

    /// The recheck for work already admitted for these revisions. A revocation the app could not write to the grants
    /// leaves the generation unchanged, so the pending list is read as well, on both sides of the suspension.
    private func isAuthorized(_ revisionIDs: Set<String>) async -> Bool {
        guard !revisionIDs.contains(where: isRevocationPending) else { return false }
        let authorized = await isAuthorized()
        return authorized && !revisionIDs.contains(where: isRevocationPending)
    }

    /// Each intent rechecks its own revision until its bytes leave.
    private func submit(_ intents: [AttributedIntent]) {
        for item in intents {
            outbound.submit([item.intent]) { [self] in await isAuthorized([item.revisionID]) }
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
    private func submitDeferred(_ runs: [DeferredRun], host: String, initialIntents: [AttributedIntent]) {
        let subjects = runs.map { PluginDiagnosticSubject(host: host, pluginID: $0.revisionID) }
        fetchDispatcher.submit(subjects: subjects) { [self] report in
            var intents = initialIntents
            for run in runs where !isRevocationPending(run.revisionID) {
                let subject = PluginDiagnosticSubject(host: host, pluginID: run.revisionID)
                do {
                    try await evaluate(run, intents: &intents)
                    report(subject, nil)
                } catch {
                    // Blamed on this revision alone: earlier ones already succeeded and later ones never run.
                    report(subject, error)
                    throw error
                }
            }
            // The complete result is validated before any send; authorization is rechecked first.
            try Task.checkCancellation()
            guard await isAuthorized() else { throw Failure.revoked }
            try Task.checkCancellation()
            submit(intents)
        }
    }

    private func evaluate(_ run: DeferredRun, intents: inout [AttributedIntent]) async throws {
        try Task.checkCancellation()
        let executor = fetchExecutor, transport = outboundTransport
        let revisions: Set = [run.revisionID]
        guard await isAuthorized(revisions) else { throw Failure.revoked }
        let authorization: @Sendable () async -> Bool = { [self] in
            guard !Task.isCancelled else { return false }
            return await isAuthorized(revisions)
        }
        let manifest = run.manifest
        let output = try await withTaskCancellationHandler {
            try await executor.runV2(packageJSON: run.packageBytes, hook: run.hook, eventJSON: run.event,
                                     configJSON: run.config)
            { request in
                let response = try await Self.fetch(request, manifest: manifest, via: transport, isAuthorized: authorization)
                // Revoked while the request was in flight: the reply never reaches the plugin.
                guard await authorization() else { throw Failure.revoked }
                return response
            }
        } onCancel: { executor.cancel() }
        guard await isAuthorized(revisions) else { throw Failure.revoked }
        let fields = try Self.validate(output: output, manifest: run.manifest, revisionID: run.revisionID, intents: &intents)
        // response.leave cannot mutate: any mutation is an invalid result.
        guard fields["mutation"] == nil else { throw Failure.invalidResult }
    }

    /// Maps a validated JS fetch onto the direct transport. Only origins and methods the approved manifest declares in
    /// `outbound` are reachable. Policy (public host, 443, headers, JSON body) is enforced by
    /// `HTTPPluginOutboundRequest.isValid` and the transport itself.
    private static func fetch(_ request: JavaScriptFetchRequest, manifest: PluginManifest,
                              via transport: any HTTPPluginOutboundTransport,
                              isAuthorized: @escaping @Sendable () async -> Bool) async throws -> JavaScriptFetchResponse
    {
        guard PluginOutboundPolicy.isAllowedURL(request.url),
              let components = URLComponents(string: request.url), let host = components.host
        else { throw JavaScriptExecutionError.invalidInput }
        guard manifest.permitsFetch(method: request.method, url: request.url) else {
            throw JavaScriptFetchUndeclaredDestination()
        }
        let path = components.percentEncodedPath.isEmpty ? "/" : components.percentEncodedPath
        let outbound = HTTPPluginOutboundRequest(host: host, path: path, headers: request.headers,
                                                 method: request.method, jsonBody: request.body)
        switch await transport.fetch(outbound, timeoutMilliseconds: request.timeoutMilliseconds,
                                     maxResponseBytes: request.maxResponseBytes, isAuthorized: isAuthorized)
        {
            case let .response(status, body): return JavaScriptFetchResponse(status: status, body: body)
            case .cancelled: throw CancellationError()
            case .rejected, .failed, .timedOut, .tooLarge: throw FetchFailure.network
        }
    }

    private enum FetchFailure: Error { case network }

    func process(_ phase: HTTPPluginPhase, request: HTTPPluginRequest, response: HTTPPluginResponse?) async throws -> Data? {
        try await admission.acquire()
        // No await inside a defer: release explicitly on every path.
        let result: PhaseResult
        do {
            // A grant can race with cancellation; honor the cancellation, but never keep the permit.
            if Task.isCancelled {
                throw JavaScriptExecutionError.cancelled
            }
            result = try await processAdmitted(phase, request: request, response: response)
        } catch {
            await admission.release()
            throw error
        }
        await admission.release()
        // The complete phase, including every result and mutation, is validated before any send.
        // No networking is awaited while a phase or VM permit is held.
        guard !Task.isCancelled else { throw JavaScriptExecutionError.cancelled }
        let authorized = await isAuthorized(result.contributors)
        // Cancelled during that wait: the phase is discarded, so none of its work may start. Nothing suspends below.
        guard !Task.isCancelled else { throw JavaScriptExecutionError.cancelled }
        guard authorized else { throw Failure.revoked }
        if result.deferred.isEmpty {
            submit(result.intents)
        } else {
            submitDeferred(result.deferred, host: request.host, initialIntents: result.intents)
        }
        return result.body
    }

    private func processAdmitted(_ phase: HTTPPluginPhase, request: HTTPPluginRequest,
                                 response: HTTPPluginResponse?) async throws -> PhaseResult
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
            guard !isRevocationPending(approved.revisionID) else { continue }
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
            guard !isRevocationPending(approved.revisionID) else { continue }
            let fields = try Self.validate(output: output, manifest: manifest, revisionID: approved.revisionID, intents: &intents)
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
        guard await isAuthorized(contributors) else { throw Failure.revoked }
        guard isEnter, !contributors.isEmpty else { return PhaseResult(intents: intents, deferred: deferred) }
        guard try JSONValue(parsing: body) != JSONValue(parsing: original) else { return PhaseResult(intents: intents) }
        return PhaseResult(body: body, intents: intents, contributors: contributors)
    }

    /// Bounds the event to granted fields before VM admission. C independently enforces the
    /// same grants; raw request identity remains available only for authoritative matching.
    private static func encode(manifest: PluginManifest, phase: HTTPPluginPhase, request: HTTPPluginRequest,
                               response: HTTPPluginResponse?, body: Data) throws -> (event: Data, config: Data)
    {
        let isResponse = phase == .responseEnter || phase == .responseLeave
        var req: [String: JSONValue] = try ["method": .string(request.method), "host": .string(request.host),
                                            "path": .string(request.path),
                                            "headers": headers(request.headers, granted: manifest.read.headers)]
        req["query"] = query(request.query, granted: manifest.read.queryKeys)
        if manifest.read.body == .json {
            if isResponse {
                // Transport retains only complete eligible forwarded request JSON. A missing
                // or unparseable associated body must not suppress an eligible response hook.
                if !request.body.isEmpty, request.body.count <= bodyLimit,
                   let forwarded = try? JSONValue(parsing: request.body)
                {
                    req["body"] = forwarded
                }
            } else {
                req["body"] = try JSONValue(parsing: body)
            }
        }
        var event: [String: JSONValue] = ["id": .string(request.id.uuidString), "phase": .string(phase.rawValue),
                                          "request": .object(req)]
        if let response, isResponse {
            var leg: [String: JSONValue] = try ["status": .integer(Int64(response.status)),
                                                "headers": headers(response.headers, granted: manifest.read.headers)]
            if manifest.read.body == .json {
                leg["body"] = try JSONValue(parsing: body)
            }
            event["response"] = .object(leg)
        }
        let eventBytes = try JSONValue.object(event).data()
        guard eventBytes.count <= JavaScriptLimits.maxEventBytes else { throw Failure.invalidResult }
        let config = try JSONValue.object(["settings": manifest.settings, "endpoints": .object([:])]).data()
        guard config.count <= JavaScriptLimits.maxConfigBytes else { throw JavaScriptExecutionError.invalidInput }
        return (eventBytes, config)
    }

    /// Strict result and action validation shared by sync and fetch runs. Appends only validated legacy HTTP intents.
    private static func validate(output: Data, manifest: PluginManifest, revisionID: String,
                                 intents: inout [AttributedIntent]) throws -> [String: JSONValue]
    {
        guard output.count <= JavaScriptLimits.maxResultBytes,
              let fields = try JSONValue(parsing: output).objectValue,
              Set(fields.keys).isSubset(of: ["actions", "mutation"]), let actions = fields["actions"]?.arrayValue,
              actions.count <= JavaScriptLimits.maxActions
        else {
            throw Failure.invalidResult
        }
        for action in actions {
            if action.objectValue?["type"]?.stringValue == "http" {
                guard manifest.schemaVersion == 2,
                      let intent = try? PluginOutboundIntent.validating(action, manifest: manifest)
                else { throw Failure.invalidResult }
                intents.append(AttributedIntent(revisionID: revisionID, intent: intent))
                guard intents.count <= JavaScriptLimits.maxActions else { throw Failure.invalidResult }
            } else {
                // Legacy webhook actions remain display-only, but must still cross a strict boundary.
                guard let fields = action.objectValue, Set(fields.keys) == ["type", "endpointId", "json"],
                      fields["type"]?.stringValue == "webhook",
                      fields["endpointId"]?.stringValue.flatMap(UUID.init(uuidString:)) != nil,
                      fields["json"] != nil else { throw Failure.invalidResult }
            }
        }
        return fields
    }

    private static func headers(_ values: [String: String], granted: [String]) throws -> JSONValue {
        var names = Set<String>()
        var result: [String: JSONValue] = [:]
        for declared in granted {
            // Manifest header names are ASCII tokens. Do not use Unicode case conversion here.
            let name = String(decoding: declared.utf8.map { (65 ... 90).contains($0) ? $0 + 32 : $0 }, as: UTF8.self)
            guard names.insert(name).inserted else { throw JavaScriptExecutionError.invalidInput }
            // Transport canonicalizes header names to lowercase; never combine ambiguous spellings.
            if let value = values[name] {
                result[name] = .string(value)
            }
        }
        return .object(result)
    }

    private static func query(_ values: [String: String], granted: [String]) -> JSONValue {
        var result: [String: JSONValue] = [:]
        // Query names are byte-exact. Swift String lookup treats canonically equivalent
        // Unicode spellings as equal and could otherwise expose an ungranted byte-key.
        for name in granted {
            if let entry = values.first(where: { name.utf8.elementsEqual($0.key.utf8) }) {
                result[name] = .string(entry.value)
            }
        }
        return .object(result)
    }
}
