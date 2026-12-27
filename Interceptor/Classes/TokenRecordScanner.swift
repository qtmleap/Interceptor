import CryptoKit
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

    /// What a deleted token must not be found again in.
    struct Exclusions: Sendable {
        /// Per host, records that are not looked at.
        var records: [String: Set<UUID>] = [:]
        /// Per host, `digest(of:)` of the tokens that are passed over, whichever record holds one.
        var tokenDigests: [String: Set<String>] = [:]
        /// Hosts not looked at: whether their token was deleted is not yet known.
        var hosts: Set<String> = []
    }

    /// What is remembered of a deleted token in place of the token itself. The session cookies of Splatoon 2 and Smash
    /// are used again for later requests, so the `X-GameWebToken` sent along tells a new capture from the deleted one.
    /// The bullet token of Splatoon 3 is issued anew each time and is enough on its own.
    static func digest(of token: AccessToken) -> String {
        let value = switch token.contentId {
            case .SP2, .SMSP: "\(token.accessToken)\0\(token.gtoken.signature)"
            default: token.accessToken
        }
        return SHA256.hash(data: Data(value.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    /// Records looked at for one search, newest first, and how many of them are read per hold of the lock.
    static let maxRecords = 50
    static let pageSize = 10
    /// Seconds each hold of the lock is waited for at most.
    static let lockTimeout: TimeInterval = 5

    /// Hosts without a capture newer than their `after` date are omitted. The records in `excluding` are not looked at,
    /// whatever their date, and its tokens are not taken from any other.
    ///
    /// The history may be cleared or pruned meanwhile, here or by the tunnel, and SwiftData aborts the process when a
    /// deleted model is read. So models are only touched under the lock the history is changed under, and none outlives
    /// it. Throws `SharedStoreLockError.lockTimeout` rather than report a partial search, and `CancellationError` once
    /// the calling task is cancelled or `shouldCancel` returns `true` while the lock is wanted. `lockURL` and `afterPage`
    /// exist for tests.
    static func scan(
        _ hosts: [String], in container: ModelContainer, after: [String: Date],
        paths: [String: [String]], excluding: Exclusions = Exclusions(),
        lockURL: URL? = nil, lockTimeout: TimeInterval = lockTimeout, shouldCancel: (() -> Bool)? = nil,
        afterPage: () throws -> Void = {},
    ) throws -> [Result] {
        let history = History(container: container, lockURL: lockURL, lockTimeout: lockTimeout, shouldCancel: shouldCancel)
        return try hosts.filter { !excluding.hosts.contains($0) }.compactMap { host in
            let since = after[host] ?? .distantPast
            let excluded = Array(excluding.records[host] ?? [])
            let deleted = excluding.tokenDigests[host] ?? []
            // Left out before the window is cut, so that they neither fill it nor count as the newest.
            let recent = #Predicate<Record> {
                $0.request.host == host && $0.capturedAt > since && !excluded.contains($0.id)
            }
            let candidates = try history.candidates(matching: recent)
            guard let newest = candidates.first?.capturedAt else { return nil }
            var match = try history.firstMatch(among: candidates.map(\.id), passingOver: deleted, afterPage: afterPage)
            // Every request to a host is recorded, so newer API calls can push the token response out of the window.
            for path in paths[host] ?? [] where match == nil && path != "/" {
                let tokenPath = #Predicate<Record> {
                    $0.request.host == host && $0.capturedAt > since && !excluded.contains($0.id) && $0.path.starts(with: path)
                }
                match = try history.firstMatch(
                    among: history.candidates(matching: tokenPath).map(\.id), passingOver: deleted, afterPage: afterPage,
                )
            }
            return Result(host: host, newest: newest, match: match)
        }
    }

    /// Whether the history still has the record `id`, asked under the lock the history is changed under.
    static func isRecorded(_ id: UUID, in container: ModelContainer, lockURL: URL?) throws -> Bool {
        let history = History(container: container, lockURL: lockURL, lockTimeout: lockTimeout, shouldCancel: nil)
        return try !history.candidates(matching: #Predicate<Record> { $0.id == id }).isEmpty
    }

    /// The IDs of every record of `host`, or, given `ids`, those of them that are still recorded.
    static func recordIDs(of host: String, among ids: [UUID]?, in container: ModelContainer, lockURL: URL?) throws -> [UUID] {
        let history = History(container: container, lockURL: lockURL, lockTimeout: lockTimeout, shouldCancel: nil)
        guard let ids else { return try history.ids(matching: #Predicate<Record> { $0.request.host == host }) }
        return try history.ids(matching: #Predicate<Record> { ids.contains($0.id) })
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

    private struct History {
        let container: ModelContainer
        let lockURL: URL?
        let lockTimeout: TimeInterval
        let shouldCancel: (() -> Bool)?

        /// The newest records matching `predicate`, as values that stay usable once they are deleted.
        func candidates(matching predicate: Predicate<Record>) throws -> [(id: UUID, capturedAt: Date)] {
            try read { context in
                var newest = TokenRecordScanner.descriptor(matching: predicate)
                newest.fetchLimit = TokenRecordScanner.maxRecords
                newest.propertiesToFetch = [\.id, \.capturedAt]
                return try context.fetch(newest).map { (id: $0.id, capturedAt: $0.capturedAt) }
            }
        }

        /// The ID of every record matching `predicate`, however many.
        func ids(matching predicate: Predicate<Record>) throws -> [UUID] {
            try read { context in
                var all = FetchDescriptor<Record>(predicate: predicate)
                all.propertiesToFetch = [\.id]
                return try context.fetch(all).map(\.id)
            }
        }

        /// Looks through `ids`, newest first, a page at a time. Records deleted since they were listed are skipped, and
        /// so are the tokens whose digest is in `deleted`.
        func firstMatch(among ids: [UUID], passingOver deleted: Set<String>, afterPage: () throws -> Void) throws -> Match? {
            for start in stride(from: 0, to: ids.count, by: TokenRecordScanner.pageSize) {
                let page = Array(ids[start ..< min(start + TokenRecordScanner.pageSize, ids.count)])
                let match: Match? = try read { context in
                    var records = TokenRecordScanner.descriptor(matching: #Predicate { page.contains($0.id) })
                    records.relationshipKeyPathsForPrefetching = [\.request, \.response]
                    for record in try context.fetch(records) {
                        // Bad or unrelated responses are ignored; they must not erase saved tokens.
                        guard let found = try? TokenRecordScanner.token(from: record),
                              !deleted.contains(TokenRecordScanner.digest(of: found)) else { continue }
                        return Match(token: found, capturedAt: record.capturedAt)
                    }
                    return nil
                }
                try afterPage()
                if let match { return match }
            }
            return nil
        }

        /// A fresh context per hold, so that no model is carried past it.
        private func read<T>(_ body: (ModelContext) throws -> T) throws -> T {
            do {
                return try SharedStoreLock.withLock(
                    lockURL: lockURL, timeout: lockTimeout,
                    shouldCancel: { shouldCancel?() == true || Task.isCancelled },
                ) {
                    try autoreleasepool { try body(ModelContext(container)) }
                }
            } catch SharedStoreLockError.cancelled {
                throw CancellationError()
            }
        }
    }
}

extension Tuberose {
    nonisolated static func token(from record: Record) throws -> AccessToken? {
        try TokenRecordScanner.token(from: record)
    }
}
