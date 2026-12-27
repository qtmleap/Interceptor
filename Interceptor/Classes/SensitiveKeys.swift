import Foundation

/// Names whose values are credentials, shared by the parameter rows and the path redactor.
enum SensitiveKeys {
    /// Matched against the whole normalized name, so words such as `monkey`, `encode` or `author` stay readable.
    private static let names: Set<String> = [
        "access_key", "access_token", "api_key", "apikey", "auth", "auth_key", "authorization", "client_secret", "code",
        "code_verifier", "cookie", "id_token", "iksm_session", "key", "password", "private_key", "proxy_authorization",
        "refresh_token", "secret", "secret_key", "session", "session_id", "sessionid", "session_state", "session_token",
        "session_token_code", "session_token_code_verifier", "set_cookie", "signing_key", "super_smash_session", "token",
        "x_api_key", "x_auth_token", "x_gamewebtoken", "_gtoken",
    ]
    /// A bare `_key` would also hide harmless names such as `sort_key` or `primary_key`, so only known kinds are listed.
    private static let suffixes = [
        "_token", "_secret", "_password", "_session", "_session_id", "_apikey", "_api_key", "_auth_key", "_secret_key",
        "_private_key", "_access_key", "_signing_key", "_subscription_key", "_client_key", "_app_key",
    ]

    static func contains(_ name: String) -> Bool {
        // The unsplit spelling keeps names such as `X-GameWebToken` or `SessionID` that camel case would break apart.
        [name.lowercased().replacingOccurrences(of: "-", with: "_"), normalized(name)].contains { candidate in
            names.contains(candidate) || suffixes.contains { candidate.hasSuffix($0) }
        }
    }

    /// `accessToken`, `Access-Token` and `APIKey` become `access_token`, `access_token` and `api_key`.
    private static func normalized(_ name: String) -> String {
        let characters = Array(name)
        var result = ""
        for (index, character) in characters.enumerated() {
            if character == "-" {
                result.append("_")
                continue
            }
            if character.isUppercase, index > 0 {
                let previous = characters[index - 1]
                let startsWord = previous.isLowercase || previous.isNumber
                    || (previous.isUppercase && index + 1 < characters.count && characters[index + 1].isLowercase)
                if startsWord { result.append("_") }
            }
            result += character.lowercased()
        }
        return result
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
