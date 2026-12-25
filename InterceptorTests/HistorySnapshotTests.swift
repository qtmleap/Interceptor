//
//  HistorySnapshotTests.swift
//  InterceptorTests
//
//  History copies survive deletion elsewhere, and large histories are deleted in batches.
//

@testable import Interceptor
@testable import Mudmouth
import SwiftData
import XCTest

@MainActor
final class HistorySnapshotTests: XCTestCase {
    private var directory: URL!

    override func setUp() async throws {
        directory = URL.temporaryDirectory.appending(path: "History-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: directory)
    }

    /// The preview group is the only public way to build related models.
    @discardableResult
    private func insert(groups: Int, into container: ModelContainer, capturedAt: Date = .now) throws -> [String] {
        let context = ModelContext(container)
        let hosts = (0 ..< groups).map { _ in "group-\(UUID().uuidString)" }
        for host in hosts {
            let group = RecordGroup()
            group.host = host
            for record in group.records {
                record.capturedAt = capturedAt
                record.response.data = Data("body".utf8)
            }
            context.insert(group)
        }
        try context.save()
        return hosts
    }

    private func count<Model: PersistentModel>(_: Model.Type, in container: ModelContainer) throws -> Int {
        try ModelContext(container).fetchCount(FetchDescriptor<Model>())
    }

    /// A second container stands in for the tunnel, which prunes while the app shows the history.
    func testSnapshotsSurviveDeletionByAnotherContainer() throws {
        let url = directory.appending(path: "history.sqlite")
        let app = try ModelContainer.open(at: url)
        let tunnel = try ModelContainer.open(at: url)
        let host = try insert(groups: 1, into: app)[0]

        let summaries = try RecordSummary.load(host: host, in: app)
        let first = try XCTUnwrap(summaries.first)
        let detail = try XCTUnwrap(RecordDetail.load(id: first.id, in: app))
        try HistoryEraser.deleteAll(in: tunnel)

        XCTAssertEqual(summaries.count, 4)
        XCTAssertEqual(summaries.map(\.code), [200, 200, 200, 200])
        XCTAssertEqual(Set(summaries.map(\.method)), ["GET", "POST", "PATCH", "PUT"])
        XCTAssertEqual(detail.responseBody?.data, Data("body".utf8))
        XCTAssertFalse(detail.requestHeaders.isEmpty)
        XCTAssertNil(try RecordDetail.load(id: first.id, in: app))
        XCTAssertTrue(try RecordSummary.load(host: host, in: app).isEmpty)
    }

    func testSummariesUseTheCopiedStatusAndFallBackForOlderRecords() throws {
        let container = try ModelContainer.open(at: directory.appending(path: "history.sqlite"))
        let host = try insert(groups: 1, into: container)[0]
        let context = ModelContext(container)
        let records = try context.fetch(FetchDescriptor<Record>())
        for (index, record) in records.enumerated() {
            record.cachedStatusCode = index == 0 ? 418 : nil
            record.cachedStatusPhrase = index == 0 ? "Teapot" : nil
        }
        let copied = records[0].id
        try context.save()

        let summaries = try RecordSummary.load(host: host, in: container)

        XCTAssertEqual(summaries.count, 4)
        XCTAssertEqual(summaries.first { $0.id == copied }?.code, 418)
        XCTAssertEqual(summaries.filter { $0.code == 200 && $0.phrase == "OK" }.count, 3)
        // Read once from the response, then kept on the record.
        let stored = try ModelContext(container).fetch(FetchDescriptor<Record>())
        XCTAssertEqual(stored.compactMap(\.cachedStatusCode).sorted(), [200, 200, 200, 418])
        XCTAssertEqual(stored.compactMap(\.cachedStatusPhrase).count, 4)
    }

    func testEveryBatchIsDeleted() throws {
        let container = try ModelContainer.open(at: directory.appending(path: "history.sqlite"))
        try insert(groups: 65, into: container)
        XCTAssertGreaterThan(try count(Record.self, in: container), 2 * HistoryEraser.batchSize)

        try HistoryEraser.deleteAll(in: container)

        XCTAssertEqual(try count(Record.self, in: container), 0)
        XCTAssertEqual(try count(RecordGroup.self, in: container), 0)
        XCTAssertEqual(try count(HTTP.Request.self, in: container), 0)
        XCTAssertEqual(try count(HTTP.Response.self, in: container), 0)
    }

    func testRecordsCapturedDuringDeletionAreKeptWhole() throws {
        let container = try ModelContainer.open(at: directory.appending(path: "history.sqlite"))
        let start = Date(timeIntervalSince1970: 1_750_000_000)
        try insert(groups: 2, into: container, capturedAt: start)
        var captured: [String] = []

        try HistoryEraser.deleteAll(in: container, batchSize: 3) {
            if captured.isEmpty {
                captured = try insert(groups: 1, into: container, capturedAt: start.addingTimeInterval(60))
            }
        }

        XCTAssertEqual(try count(Record.self, in: container), 4)
        XCTAssertEqual(try count(RecordGroup.self, in: container), 1)
        let kept = try RecordSummary.load(host: XCTUnwrap(captured.first), in: container)
        XCTAssertEqual(kept.count, 4)
        for summary in kept {
            XCTAssertEqual(try RecordDetail.load(id: summary.id, in: container)?.responseBody?.data, Data("body".utf8))
        }
    }

    func testRecordsStampedInTheFutureAreDeletedToo() throws {
        let container = try ModelContainer.open(at: directory.appending(path: "history.sqlite"))
        try insert(groups: 1, into: container, capturedAt: .now.addingTimeInterval(86_400))

        try HistoryEraser.deleteAll(in: container)

        XCTAssertEqual(try count(Record.self, in: container), 0)
    }

    func testDeletingAdvancesTheRevisionAndClearsDiagnostics() async throws {
        let fixture = try TuberoseFixture(testCase: self)
        try fixture.insertSplatoon2Record(session: "one")
        let tuberose = fixture.makeTuberose()
        let subject = PluginDiagnosticSubject(host: "a.example.com", pluginID: "plugin|1")
        fixture.diagnostics.record(subject, .executed, at: .now.addingTimeInterval(-1))
        XCTAssertEqual(fixture.diagnostics.entries().count, 1)

        try await tuberose.clearAllHistory(in: fixture.context)
        XCTAssertEqual(tuberose.historyRevision, 1)
        XCTAssertEqual(fixture.diagnostics.entries().count, 1, "Clearing requests keeps diagnostics")

        try await tuberose.clearAllCapturedData(in: fixture.context)
        XCTAssertEqual(tuberose.historyRevision, 2)
        XCTAssertTrue(fixture.diagnostics.entries().isEmpty)
    }

    func testWithdrawingConsentClearsDiagnostics() throws {
        let fixture = try TuberoseFixture(testCase: self)
        fixture.diagnostics.record(PluginDiagnosticSubject(host: "a.example.com", pluginID: nil), .executed,
                                   at: .now.addingTimeInterval(-1))
        fixture.diagnostics.flush()

        fixture.makeTuberose().withdrawCaptureConsent()

        XCTAssertTrue(fixture.diagnostics.entries().isEmpty)
    }
}
