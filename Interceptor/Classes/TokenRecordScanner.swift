import Foundation
import Mudmouth
import SwiftData

/// Finds access tokens in captured records. Everything here runs off the main actor with its own context.
enum TokenRecordScanner {
    /// Token responses are small; a larger body is never parsed.
    static let maxBodyBytes = 2 * 1_024 * 1_024

    struct Match: Sendable {
        let token: AccessToken
        let capturedAt: Date
    }

    struct Result: Sendable {
        let host: String
        /// The newest capture seen for the host, whether or not it held a token.
        let newest: Date
        let match: Match?
    }

    /// Hosts without a capture newer than their `after` date are omitted.
    static func scan(_ hosts: [String], in container: ModelContainer, after: [String: Date], paths: [String: [String]]) throws -> [Result] {
        let context = ModelContext(container)
        return try hosts.compactMap { host in
            let since = after[host] ?? .distantPast
            let recent = #Predicate<Record> { $0.request.host == host && $0.capturedAt > since }
            var newestOnly = descriptor(matching: recent)
            newestOnly.fetchLimit = 1
            guard let newest = try context.fetch(newestOnly).first?.capturedAt else { return nil }
            var match = try firstMatch(recent, in: context)
            // Every request to a host is recorded, so newer API calls can push the token response out of the window.
            for path in paths[host] ?? [] where match == nil && path != "/" {
                let tokenPath = #Predicate<Record> {
                    $0.request.host == host && $0.capturedAt > since && $0.path.starts(with: path)
                }
                match = try firstMatch(tokenPath, in: context)
            }
            return Result(host: host, newest: newest, match: match)
        }
    }

    static func token(from record: Record) throws -> AccessToken? {
        let host = record.request.host
        let headers = record.request.headers.values
        let cookies = record.request.cookies.values
        let gtokenHeader = headers.first { $0.key.caseInsensitiveCompare("X-GameWebToken") == .orderedSame }?.value
        switch host {
            case "app.smashbros.nintendo.net":
                guard let token = cookies.first(where: { $0.key == "super_smash_session" })?.value,
                      let gtoken = gtokenHeader else { return nil }
                return try AccessToken(contentId: .SMSP, host: host, gtoken: gtoken, accessToken: token, capturedAt: record.capturedAt)
            case "app.splatoon2.nintendo.net":
                guard let token = cookies.first(where: { $0.key == "iksm_session" })?.value,
                      let gtoken = gtokenHeader else { return nil }
                return try AccessToken(contentId: .SP2, host: host, gtoken: gtoken, accessToken: token, capturedAt: record.capturedAt)
            case "api.lp1.av5ja.srv.nintendo.net":
                guard let data = record.response.boundedBodyData(maxBytes: maxBodyBytes),
                      let body = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                      let token = body["bulletToken"] as? String,
                      let gtoken = cookies.first(where: { $0.key == "_gtoken" })?.value else { return nil }
                return try AccessToken(contentId: .SP3, host: host, gtoken: gtoken, accessToken: token, capturedAt: record.capturedAt)
            default:
                return nil
        }
    }

    private static func descriptor(matching predicate: Predicate<Record>) -> FetchDescriptor<Record> {
        FetchDescriptor<Record>(predicate: predicate, sortBy: [SortDescriptor(\Record.capturedAt, order: .reverse)])
    }

    private static func firstMatch(_ predicate: Predicate<Record>, in context: ModelContext) throws -> Match? {
        var limited = descriptor(matching: predicate)
        limited.fetchLimit = 50
        // Bad or unrelated responses are ignored; they must not erase saved tokens.
        return try context.fetch(limited).lazy.compactMap { record in
            guard let found = try? token(from: record) else { return nil }
            return Match(token: found, capturedAt: record.capturedAt)
        }.first
    }
}

extension Tuberose {
    nonisolated static func token(from record: Record) throws -> AccessToken? {
        try TokenRecordScanner.token(from: record)
    }
}
