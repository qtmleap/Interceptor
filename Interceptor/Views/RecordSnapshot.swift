import Foundation
import Mudmouth
import SwiftData

// History screens only ever hold these copies. The tunnel prunes old records while the app is open, and touching a
// deleted model object traps. So the copies are made under the lock the history is changed under, and every load throws
// `SharedStoreLockError.lockTimeout` when another holder keeps it. A load whose task is cancelled, or whose
// `shouldCancel` returns `true`, stops waiting and throws `CancellationError`. Tests replace that lock and shorten the
// wait for it.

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
    static func load(
        in container: ModelContainer, failures: [CaptureFailure] = [], lockURL: URL? = nil, lockTimeout: TimeInterval = 5,
        shouldCancel: (() -> Bool)? = nil,
    ) throws -> [HostSummary] {
        let recorded = try container.readHistory(
            lockURL: lockURL, timeout: lockTimeout, shouldCancel: shouldCancel,
        ) { context in
            try context.fetch(FetchDescriptor<RecordGroup>(sortBy: [SortDescriptor(\.host)])).map { group in
                let host = group.host
                let records = FetchDescriptor<Record>(predicate: #Predicate { $0.host?.host == host })
                return try HostSummary(host: host, count: context.fetchCount(records))
            }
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

    /// The host's records in a fresh context, unsorted. Bodies are not loaded. The lock is held for one page at a time,
    /// so that the tunnel is not kept waiting.
    static func load(
        host: String, in container: ModelContainer, lockURL: URL? = nil, lockTimeout: TimeInterval = 5,
        shouldCancel: (() -> Bool)? = nil,
    ) throws -> [RecordSummary] {
        var summaries: [RecordSummary] = []
        var seen = Set<UUID>()
        var offset = 0
        while true {
            try Task.checkCancellation()
            var descriptor = FetchDescriptor<Record>(
                predicate: #Predicate { $0.host?.host == host },
                sortBy: [SortDescriptor(\Record.capturedAt, order: .reverse)],
            )
            descriptor.fetchLimit = pageSize
            descriptor.fetchOffset = offset
            let page = try container.readHistory(
                lockURL: lockURL, timeout: lockTimeout, shouldCancel: shouldCancel,
            ) { context in
                try context.fetch(descriptor).map(PageRow.init)
            }
            // A record captured between two pages shifts them, so one can be met twice.
            for row in page where seen.insert(row.id).inserted {
                // Takes the lock again, which is not reentrant, so this stays outside the hold of the page.
                guard let status = try row.status ?? storedStatus(
                    of: row.id, in: container, lockURL: lockURL, lockTimeout: lockTimeout, shouldCancel: shouldCancel,
                ) else { continue }
                summaries.append(RecordSummary(
                    id: row.id, method: row.method, path: row.path,
                    code: status.code, phrase: status.phrase, timestamp: row.timestamp,
                ))
            }
            guard page.count == pageSize else { return summaries }
            offset += pageSize
        }
    }

    /// What is copied of a record while its page is read. `status` is `nil` for records saved before it was copied.
    private struct PageRow {
        let id: UUID
        let method: String
        let path: String
        let timestamp: Date
        let status: (code: Int, phrase: String)?

        init(_ record: Record) {
            id = record.id
            method = record.method
            path = record.path
            timestamp = record.capturedAt
            status = record.cachedStatusCode.flatMap { code in
                record.cachedStatusPhrase.map { (code: code, phrase: $0) }
            }
        }
    }

    /// For records saved before the status was copied. The response comes with its body, so each one gets its own hold
    /// and context and is released before the next, and the copy is stored so that this happens only once. `nil` once
    /// the record was deleted.
    private static func storedStatus(
        of id: UUID, in container: ModelContainer, lockURL: URL?, lockTimeout: TimeInterval, shouldCancel: (() -> Bool)?,
    ) throws -> (code: Int, phrase: String)? {
        try container.readHistory(lockURL: lockURL, timeout: lockTimeout, shouldCancel: shouldCancel) { context in
            var descriptor = FetchDescriptor<Record>(predicate: #Predicate { $0.id == id })
            descriptor.fetchLimit = 1
            descriptor.relationshipKeyPathsForPrefetching = [\.response]
            guard let record = try context.fetch(descriptor).first else { return nil }
            let status = (code: Int(record.response.code), phrase: record.response.phrase)
            record.cachedStatusCode = status.code
            record.cachedStatusPhrase = status.phrase
            // Losing this only means reading the response again next time.
            try? context.save()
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
    static func load(
        id: UUID, in container: ModelContainer, lockURL: URL? = nil, lockTimeout: TimeInterval = 5,
        shouldCancel: (() -> Bool)? = nil,
    ) throws -> RecordDetail? {
        var descriptor = FetchDescriptor<Record>(predicate: #Predicate { $0.id == id })
        descriptor.fetchLimit = 1
        descriptor.relationshipKeyPathsForPrefetching = [\.request, \.response]
        return try container.readHistory(lockURL: lockURL, timeout: lockTimeout, shouldCancel: shouldCancel) { context in
            try context.fetch(descriptor).first.map(RecordDetail.init)
        }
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

private extension ModelContainer {
    /// Runs `body` with a fresh context while no one changes the history. No model may leave `body`, and it must not take
    /// the lock again.
    func readHistory<T>(
        lockURL: URL?, timeout: TimeInterval, shouldCancel: (() -> Bool)?, _ body: (ModelContext) throws -> T,
    ) throws -> T {
        do {
            return try SharedStoreLock.withLock(
                lockURL: lockURL, timeout: timeout, shouldCancel: { shouldCancel?() == true || Task.isCancelled },
            ) {
                try autoreleasepool { try body(ModelContext(self)) }
            }
        } catch SharedStoreLockError.cancelled {
            throw CancellationError()
        }
    }
}
