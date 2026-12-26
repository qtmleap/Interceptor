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
        XCTAssertTrue(try RecordDetail.exists(id: first.id, in: app))
        try HistoryEraser.deleteAll(in: tunnel)

        XCTAssertEqual(summaries.count, 4)
        XCTAssertEqual(summaries.map(\.code), [200, 200, 200, 200])
        XCTAssertEqual(Set(summaries.map(\.method)), ["GET", "POST", "PATCH", "PUT"])
        XCTAssertEqual(detail.responseBody?.data, Data("body".utf8))
        XCTAssertFalse(detail.requestHeaders.isEmpty)
        XCTAssertNil(try RecordDetail.load(id: first.id, in: app))
        XCTAssertFalse(try RecordDetail.exists(id: first.id, in: app), "An open detail screen learns of the deletion")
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

        try HistoryEraser.deleteAll(in: container, batchSize: 3, afterBatch: {
            if captured.isEmpty {
                captured = try insert(groups: 1, into: container, capturedAt: start.addingTimeInterval(60))
            }
        })

        XCTAssertEqual(try count(Record.self, in: container), 4)
        XCTAssertEqual(try count(RecordGroup.self, in: container), 1)
        let kept = try RecordSummary.load(host: XCTUnwrap(captured.first), in: container)
        XCTAssertEqual(kept.count, 4)
        for summary in kept {
            XCTAssertEqual(try RecordDetail.load(id: summary.id, in: container)?.responseBody?.data, Data("body".utf8))
        }
    }

    private func recordIDs(in container: ModelContainer) throws -> Set<UUID> {
        try Set(ModelContext(container).fetch(FetchDescriptor<Record>()).map(\.id))
    }

    /// The tunnel writes and prunes between batches, with its clock set back.
    func testConcurrentCaptureAndPruningNeverUseUpTheDeletionOfOriginalRecords() throws {
        let url = directory.appending(path: "history.sqlite")
        let lockURL = directory.appending(path: "store.lock")
        let app = try ModelContainer.open(at: url)
        let tunnel = try ModelContainer.open(at: url)
        try insert(groups: 3, into: app)
        let originals = try recordIDs(in: app)
        var captured: Set<UUID>?

        let epochURL = directory.appending(path: "epoch.json")
        try HistoryEraser.deleteAll(in: app, batchSize: 3, lockURL: lockURL, epochURL: epochURL, afterBatch: {
            guard captured == nil else { return }
            // Not reentrant, so this only returns because the lock is released between batches.
            try SharedStoreLock.withLock(lockURL: lockURL) {
                try insert(groups: 1, into: tunnel, capturedAt: Date(timeIntervalSince1970: 0))
                captured = try recordIDs(in: tunnel).subtracting(originals)
                let context = ModelContext(tunnel)
                let pending = try context.fetch(FetchDescriptor<Record>()).filter { originals.contains($0.id) }
                for record in pending.prefix(4) {
                    let (request, response) = (record.request, record.response)
                    context.delete(record)
                    context.delete(request)
                    context.delete(response)
                }
                try context.save()
            }
        })

        let kept = try XCTUnwrap(captured)
        XCTAssertEqual(kept.count, 4)
        XCTAssertEqual(try recordIDs(in: app), kept, "Every original is gone and every later capture is kept")
        for id in kept {
            XCTAssertEqual(try RecordDetail.load(id: id, in: app)?.responseBody?.data, Data("body".utf8))
        }
    }

    func testDeletionStopsBetweenBatchesWhenAskedTo() throws {
        let container = try ModelContainer.open(at: directory.appending(path: "history.sqlite"))
        let lockURL = directory.appending(path: "store.lock")
        try insert(groups: 2, into: container)
        var shouldStop = false

        XCTAssertThrowsError(try HistoryEraser.deleteAll(
            in: container, batchSize: 3, lockURL: lockURL, epochURL: directory.appending(path: "epoch.json"),
            shouldStop: { shouldStop },
        ) { shouldStop = true }) {
            XCTAssertTrue($0 is HistoryEraser.Interrupted)
        }

        XCTAssertEqual(try count(Record.self, in: container), 5, "The first batch stays deleted")
        XCTAssertNoThrow(try SharedStoreLock.withLock(lockURL: lockURL) {})
    }

    func testHostSummariesCountWhatAnotherContainerWrote() throws {
        let url = directory.appending(path: "history.sqlite")
        let app = try ModelContainer.open(at: url)
        XCTAssertTrue(try HostSummary.load(in: app).isEmpty)

        let host = try insert(groups: 1, into: ModelContainer.open(at: url))[0]

        XCTAssertEqual(try HostSummary.load(in: app), [HostSummary(host: host, count: 4)])
    }

    func testAFailedRefreshKeepsWhatIsShown() {
        struct ReadFailure: Error {}
        var phase = LoadPhase<[Int]>.loading

        XCTAssertFalse(phase.resolve(.failure(ReadFailure())))
        XCTAssertNil(phase.value)
        guard case .failed = phase else { return XCTFail("A first load that fails is not an empty list") }
        XCTAssertFalse(phase.resolve(.success([1])))
        XCTAssertTrue(phase.resolve(.failure(ReadFailure())))
        XCTAssertEqual(phase.value, [1])
    }

    func testTheTunnelsNotificationRefreshesOnceForABurst() async throws {
        let tuberose = try TuberoseFixture(testCase: self).makeTuberose()
        tuberose.observeHistoryChanges()

        for _ in 0 ..< 20 {
            CFNotificationCenterPostNotification(
                CFNotificationCenterGetDarwinNotifyCenter(),
                CFNotificationName(ProxyRecorder.historyDidChangeNotification as CFString), nil, nil, true,
            )
        }

        let refreshed = await waitUntil { tuberose.historyRevision > 0 }
        XCTAssertTrue(refreshed)
        try await Task.sleep(for: .milliseconds(1_500))
        XCTAssertLessThanOrEqual(tuberose.historyRevision, 2)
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

    func testWithdrawingConsentClearsDiagnostics() async throws {
        let fixture = try TuberoseFixture(testCase: self)
        fixture.diagnostics.record(PluginDiagnosticSubject(host: "a.example.com", pluginID: nil), .executed,
                                   at: .now.addingTimeInterval(-1))
        fixture.diagnostics.flush()

        await fixture.makeTuberose().withdrawCaptureConsentAndWait {}

        XCTAssertTrue(fixture.diagnostics.entries().isEmpty)
    }
}
