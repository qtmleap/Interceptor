import AutomationCore
import AutomationRuntime
import Foundation
import MudmouthHTTPHooks

/// What a phase hands on, and the strict boundaries between it, the plugin VM and the transport.
extension HTTPPluginProcessor {
    struct PhaseResult: Sendable {
        var body: Data?
        var intents: [AttributedIntent] = []
        /// response.leave evaluations: built under the permit, run only after it is released.
        var deferred: [DeferredRun] = []
        /// Revisions whose mutation is part of `body`, or was read by the work left to do.
        var contributors: Set<String> = []
    }

    /// An outbound intent stays tied to the revision that asked for it, so a later revocation drops exactly that one.
    struct AttributedIntent: Sendable {
        let revisionID: String
        let intent: PluginOutboundIntent
        /// Revisions whose mutations were in what its plugin read, so it stands only while they do.
        var inputs: Set<String> = []

        var revisions: Set<String> {
            inputs.union([revisionID])
        }
    }

    struct DeferredRun: Sendable {
        let revisionID: String
        let manifest: PluginManifest
        let packageBytes: Data
        let hook: JavaScriptHook
        let event: Data
        let config: Data
    }

    /// Maps a validated JS fetch onto the direct transport. Only origins and methods the approved manifest declares in
    /// `outbound` are reachable. Policy (public host, 443, headers, JSON body) is enforced by
    /// `HTTPPluginOutboundRequest.isValid` and the transport itself.
    static func fetch(_ request: JavaScriptFetchRequest, manifest: PluginManifest,
                      via transport: any HTTPPluginOutboundTransport, isPermitted: @escaping @Sendable () -> Bool,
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
                                                 method: request.method, jsonBody: request.body, isPermitted: isPermitted)
        switch await transport.fetch(outbound, timeoutMilliseconds: request.timeoutMilliseconds,
                                     maxResponseBytes: request.maxResponseBytes, isAuthorized: isAuthorized)
        {
            case let .response(status, body): return JavaScriptFetchResponse(status: status, body: body)
            case .cancelled: throw CancellationError()
            case .rejected, .failed, .timedOut, .tooLarge: throw FetchFailure.network
        }
    }

    private enum FetchFailure: Error { case network }

    /// Bounds the event to granted fields before VM admission. C independently enforces the
    /// same grants; raw request identity remains available only for authoritative matching.
    static func encode(manifest: PluginManifest, phase: HTTPPluginPhase, request: HTTPPluginRequest,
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
    static func validate(output: Data, manifest: PluginManifest, revisionID: String,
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
