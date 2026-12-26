import AutomationCore
import Foundation

struct HTTPPluginOutboundRequest: Sendable {
    let host: String
    let path: String
    let headers: [String: String]
    let method: String
    /// Exact strict-JSON UTF-8 bytes captured at send time; only POST/PUT may carry one.
    let jsonBody: Data?

    init(host: String, path: String, headers: [String: String], method: String = "GET", jsonBody: Data? = nil) {
        self.host = host
        self.path = path
        self.headers = headers
        self.method = method
        self.jsonBody = jsonBody
    }

    /// Defense in depth after manifest/result validation. All HTTP framing is owned here.
    var isValid: Bool {
        guard ["GET", "POST", "PUT"].contains(method) else { return false }
        if let jsonBody {
            guard method != "GET", PluginOutboundPolicy.isAllowedJSONBody(jsonBody),
                  headers["content-type"].map({ $0 == "application/json" }) ?? true else { return false }
        }
        guard !host.contains("/"), path.hasPrefix("/"),
              PluginOutboundPolicy.isAllowedURL("https://" + host + path),
              headers.count <= PluginOutboundPolicy.maxDeclaredHeaders else { return false }
        var size = 0
        for (name, value) in headers {
            guard PluginOutboundPolicy.isAllowedHeaderName(name), PluginOutboundPolicy.isAllowedHeaderValue(value),
                  value.utf8.count <= PluginOutboundPolicy.maxHeaderValueBytes else { return false }
            size += value.utf8.count
        }
        return size <= PluginOutboundPolicy.maxTotalHeaderValueBytes
    }
}

enum HTTPPluginOutboundOutcome: Sendable, Equatable {
    case response(Int)
    case rejected
    case failed
    case cancelled
    case timedOut
    case tooLarge
}

/// Standard-fetch result: only status and the strictly framed, identity-encoded, UTF-8 body.
enum HTTPPluginFetchOutcome: Sendable, Equatable {
    case response(status: Int, body: Data)
    case rejected
    case failed
    case cancelled
    case timedOut
    case tooLarge
}
