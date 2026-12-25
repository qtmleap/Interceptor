import Foundation
import Mudmouth
import SwiftData
import SwiftyLogger

// History screens only ever hold these copies. The tunnel prunes old records while the app is open, and touching a
// deleted model object traps.

/// What one host's row shows on Home.
struct HostSummary: Identifiable, Equatable, Sendable {
    let host: String
    let count: Int
    /// Exchanges that never completed. A host can have only these.
    var failureCount = 0

    var id: String {
        host
    }

    /// Read in a fresh context, so that what the tunnel wrote from its own process is seen.
    static func load(in container: ModelContainer, failures: [CaptureFailure] = []) throws -> [HostSummary] {
        let context = ModelContext(container)
        let recorded = try context.fetch(FetchDescriptor<RecordGroup>(sortBy: [SortDescriptor(\.host)])).map { group in
            let host = group.host
            let records = FetchDescriptor<Record>(predicate: #Predicate { $0.host?.host == host })
            return try HostSummary(host: host, count: context.fetchCount(records))
        }
        return merged(recorded, failures: failures)
    }

    /// Adds each failure to its host, ignoring case. A host without records gets a row of its own.
    private static func merged(_ recorded: [HostSummary], failures: [CaptureFailure]) -> [HostSummary] {
        var summaries = recorded
        var indices: [String: Int] = [:]
        for (index, summary) in summaries.enumerated() {
            indices[summary.host.lowercased()] = index
        }
        for failure in failures {
            let key = failure.host.lowercased()
            if let index = indices[key] {
                summaries[index].failureCount += 1
            } else {
                indices[key] = summaries.count
                summaries.append(HostSummary(host: failure.host, count: 0, failureCount: 1))
            }
        }
        // The order the fetch of the groups sorts by.
        return summaries.sorted { $0.host.localizedStandardCompare($1.host) == .orderedAscending }
    }
}

/// What one history row shows.
struct RecordSummary: Identifiable, Equatable, Sendable {
    let id: UUID
    let method: String
    let path: String
    let code: Int
    let phrase: String
    let timestamp: Date

    private static let pageSize = 100

    /// The host's records in a fresh context, unsorted. Bodies are not loaded. Tests replace the lock shared with the
    /// tunnel and shorten the wait for it.
    static func load(
        host: String, in container: ModelContainer, lockURL: URL? = nil, lockTimeout: TimeInterval = 5,
    ) throws -> [RecordSummary] {
        var summaries: [RecordSummary] = []
        var seen = Set<UUID>()
        var offset = 0
        var backfills = true
        while true {
            try Task.checkCancellation()
            let context = ModelContext(container)
            var descriptor = FetchDescriptor<Record>(
                predicate: #Predicate { $0.host?.host == host },
                sortBy: [SortDescriptor(\Record.capturedAt, order: .reverse)],
            )
            descriptor.fetchLimit = pageSize
            descriptor.fetchOffset = offset
            let records = try context.fetch(descriptor)
            // A record captured between two pages shifts them, so one can be met twice.
            for record in records where seen.insert(record.id).inserted {
                let status: (code: Int, phrase: String)
                if let code = record.cachedStatusCode, let phrase = record.cachedStatusPhrase {
                    status = (code, phrase)
                } else if let stored = try storedStatus(
                    of: record.id, in: container, lockURL: lockURL, lockTimeout: lockTimeout, backfills: &backfills,
                ) {
                    status = stored
                } else {
                    continue
                }
                summaries.append(RecordSummary(
                    id: record.id, method: record.method, path: record.path,
                    code: status.code, phrase: status.phrase, timestamp: record.capturedAt,
                ))
            }
            guard records.count == pageSize else { return summaries }
            offset += pageSize
        }
    }

    /// For records saved before the status was copied. The response comes with its body, so each one gets its own
    /// context and is released before the next, and the copy is stored so that this happens only once. `backfills` ends
    /// up `false` once the lock could not be taken, so that one load waits for a stuck holder only once.
    private static func storedStatus(
        of id: UUID, in container: ModelContainer, lockURL: URL?, lockTimeout: TimeInterval, backfills: inout Bool,
    ) throws -> (code: Int, phrase: String)? {
        try autoreleasepool {
            var descriptor = FetchDescriptor<Record>(predicate: #Predicate { $0.id == id })
            descriptor.fetchLimit = 1
            descriptor.relationshipKeyPathsForPrefetching = [\.response]
            let context = ModelContext(container)
            guard let record = try context.fetch(descriptor).first else { return nil }
            let status = (code: Int(record.response.code), phrase: record.response.phrase)
            guard backfills else { return status }
            record.cachedStatusCode = status.code
            record.cachedStatusPhrase = status.phrase
            // Losing this, to a pruning for instance, only means reading the response again next time.
            do {
                try SharedStoreLock.withLock(lockURL: lockURL, timeout: lockTimeout) { try? context.save() }
            } catch {
                backfills = false
                SwiftyLogger.error("Failed to lock the history for a status backfill: \(error)")
            }
            return status
        }
    }
}

/// One name and value shown in a parameter list.
struct DisplayParameter: Equatable, Sendable {
    let key: String
    let value: String
}

/// A captured body as recorded, before any decoding.
struct CapturedBody: Equatable, Sendable {
    let data: Data
    let contentEncoding: String
    let isTruncated: Bool

    init(data: Data, headers: [HeaderField], isTruncated: Bool) {
        self.data = data
        contentEncoding = headers.filter { $0.name.caseInsensitiveCompare("Content-Encoding") == .orderedSame }
            .map(\.value)
            .joined(separator: ",")
        self.isTruncated = isTruncated
    }
}

/// Everything the detail screen shows about one record. Lists keep the wire order and every repeated name.
struct RecordDetail: Equatable, Sendable {
    let method: String
    let path: String
    let code: Int
    let phrase: String
    let requestHeaders: [DisplayParameter]
    let queries: [DisplayParameter]
    let cookies: [DisplayParameter]
    let requestBody: CapturedBody?
    let responseHeaders: [DisplayParameter]
    let responseCookies: [DisplayParameter]
    let responseBody: CapturedBody?

    /// Asks the store without reading the record or its bodies.
    static func exists(id: UUID, in container: ModelContainer) throws -> Bool {
        try ModelContext(container).fetchCount(FetchDescriptor<Record>(predicate: #Predicate { $0.id == id })) > 0
    }

    /// `nil` once the record was pruned or deleted.
    static func load(id: UUID, in container: ModelContainer) throws -> RecordDetail? {
        var descriptor = FetchDescriptor<Record>(predicate: #Predicate { $0.id == id })
        descriptor.fetchLimit = 1
        // Loaded together with the record, so a pruning in between cannot pull them away.
        descriptor.relationshipKeyPathsForPrefetching = [\.request, \.response]
        let context = ModelContext(container)
        return try context.fetch(descriptor).first.map(RecordDetail.init)
    }

    private init(_ record: Record) {
        let (request, response) = (record.request, record.response)
        let fields = { (headers: [HeaderField]) in headers.map { DisplayParameter(key: $0.name, value: $0.value) } }
        let values = { (parameters: HTTP.Parameters) in parameters.values.map { DisplayParameter(key: $0.key, value: $0.value) } }
        let body = { (data: Data?, headers: [HeaderField], isTruncated: Bool) -> CapturedBody? in
            guard let data, !data.isEmpty else { return nil }
            return CapturedBody(data: data, headers: headers, isTruncated: isTruncated)
        }
        method = record.method
        path = record.path
        code = Int(response.code)
        phrase = response.phrase
        requestHeaders = fields(request.orderedHeaders)
        queries = values(record.queries)
        cookies = values(record.cookies)
        requestBody = body(request.data, request.orderedHeaders, request.isBodyTruncated)
        responseHeaders = fields(response.orderedHeaders)
        responseCookies = values(response.cookies)
        responseBody = body(response.data, response.orderedHeaders, response.isBodyTruncated)
    }
}
