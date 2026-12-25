import Foundation

/// Names whose values are credentials, shared by the parameter rows and the path redactor.
enum SensitiveKeys {
    /// Matched against the whole name, so words such as `monkey`, `encode` or `author` stay readable.
    private static let names: Set<String> = [
        "access_token", "api-key", "apikey", "auth", "authorization", "client_secret", "code", "code_verifier", "cookie",
        "id_token", "iksm_session", "key", "password", "proxy-authorization", "refresh_token", "secret", "session",
        "session_id", "sessionid", "session_state", "session_token", "session_token_code", "session_token_code_verifier", "set-cookie",
        "super_smash_session", "token", "x-api-key", "x-auth-token", "x-gamewebtoken", "_gtoken",
    ]
    private static let suffixes = [
        "_token", "-token", "_secret", "-secret", "_password", "-password", "_key", "-key", "_session", "-session",
    ]

    static func contains(_ name: String) -> Bool {
        let name = name.lowercased()
        return names.contains(name) || suffixes.contains { name.hasSuffix($0) }
    }
}

/// Masks credentials carried in a path's query. Everything else is kept byte for byte.
enum SensitivePathRedactor {
    static let mask = "•••"

    static func redact(_ path: String) -> String {
        guard let mark = path.firstIndex(of: "?") else { return path }
        var query = path[path.index(after: mark)...]
        var fragment: Substring = ""
        if let hash = query.firstIndex(of: "#") {
            fragment = query[hash...]
            query = query[..<hash]
        }
        let items = query.split(separator: "&", omittingEmptySubsequences: false).map { item -> String in
            guard let equals = item.firstIndex(of: "="), item.index(after: equals) < item.endIndex else { return String(item) }
            let name = String(item[..<equals])
            guard SensitiveKeys.contains(name.removingPercentEncoding ?? name) else { return String(item) }
            return "\(name)=\(mask)"
        }
        return path[...mark] + items.joined(separator: "&") + fragment
    }
}
