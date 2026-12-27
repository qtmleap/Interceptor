import Foundation
import Mudmouth

extension [String: String] {
    var host: String? {
        value(forKey: "Host")
    }

    var cookies: [String: String]? {
        guard let value: String = first(where: { $0.key.lowercased() == "cookie" })?.value as? String
        else {
            return nil
        }
        return value.split(separator: ";").reduce(into: [String: String]()) { result, component in
            let parts = component.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            if parts.count == 2, !parts[0].isEmpty {
                result[parts[0]] = parts[1]
            }
        }
    }

    func value(forKey key: String) -> String? {
        first(where: { $0.key.caseInsensitiveCompare(key) == .orderedSame })?.value
    }
}

extension [String: Any] {
    func value(forKey key: String) -> Any? {
        first(where: { $0.key == key })?.value
    }
}

extension [HTTP.Parameter] {
    var host: String? {
        value(forKey: "Host")
    }

    func value(forKey key: String) -> String? {
        first(where: { $0.key == key })?.value
    }
}

extension [AnyHashable: Any] {
    func data(forKey key: String) -> Data? {
        guard let value = (self[key] as? String).map(\.base64DecodedString),
              let data: Data = value?.data(using: .utf8)
        else {
            return nil
        }
        return data
    }
}
