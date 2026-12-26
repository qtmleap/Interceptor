//
//  HistoryEraserRollbackTests.swift
//  InterceptorTests
//
//  A deletion that cannot be saved is rolled back and loses nothing.
//

@testable import Interceptor
@testable import Mudmouth
import NIOHTTP1
import SwiftData
import XCTest

@MainActor
final class HistoryEraserRollbackTests: XCTestCase {
    private struct SaveFailure: Error {}

    private var directory: URL!

    override func setUp() async throws {
        directory = URL.temporaryDirectory.appending(path: "Rollback-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: directory)
    }

    /// Written through one container and deleted through another, so nothing is loaded when the deletion starts.
    private func makeStore() throws -> URL {
        let url = directory.appending(path: "history.sqlite")
        let context = try ModelContext(ModelContainer.open(at: url))
        let group = RecordGroup()
        group.host = "group-\(UUID().uuidString)"
        for record in group.records {
            record.response.data = Data("body".utf8)
        }
        context.insert(group)
        try context.save()
        return url
    }

    private func count<Model: PersistentModel>(_: Model.Type, in container: ModelContainer) throws -> Int {
        try ModelContext(container).fetchCount(FetchDescriptor<Model>())
    }

    func testAFailedSaveOfADeletionKeepsEveryRecordWhole() throws {
        let container = try ModelContainer.open(at: makeStore())
        let lockURL = directory.appending(path: "store.lock")
        let epochURL = directory.appending(path: "epoch.json")
        var failures = 0

        XCTAssertThrowsError(try HistoryEraser.deleteAll(in: container, lockURL: lockURL, epochURL: epochURL, save: { context in
            guard context.deletedModelsArray.isEmpty else {
                failures += 1
                throw SaveFailure()
            }
            try context.save()
        })) {
            XCTAssertTrue($0 is SaveFailure)
        }

        XCTAssertEqual(failures, 1)
        XCTAssertEqual(try count(Record.self, in: container), 4)
        XCTAssertEqual(try count(HTTP.Request.self, in: container), 4)
        XCTAssertEqual(try count(HTTP.Response.self, in: container), 4)
        XCTAssertEqual(try count(RecordGroup.self, in: container), 1)
        for record in try ModelContext(container).fetch(FetchDescriptor<Record>()) {
            XCTAssertEqual(record.response.data, Data("body".utf8))
        }

        try HistoryEraser.deleteAll(in: container, lockURL: lockURL, epochURL: epochURL)

        XCTAssertEqual(try count(Record.self, in: container), 0)
        XCTAssertEqual(try count(HTTP.Request.self, in: container), 0)
        XCTAssertEqual(try count(HTTP.Response.self, in: container), 0)
    }

    /// Messages without a record, as older versions could leave them.
    private func insertOrphans(_ count: Int, into container: ModelContainer) throws {
        let context = ModelContext(container)
        for index in 0 ..< count {
            let head = HTTPRequestHead(version: .http1_1, method: .GET, uri: "/orphan/\(index)", headers: ["Host": "a.com"])
            let request = HTTP.Request(head: head)
            let response = HTTP.Response(head: .init(version: .http1_1, status: .ok))
            request.data = Data("orphan".utf8)
            response.data = Data("orphan".utf8)
            context.insert(request)
            context.insert(response)
        }
        try context.save()
    }

    /// A capture that arrives during the deletion must neither be swept nor keep the orphans from being swept.
    func testOrphansAreSweptWhileARecordCapturedDuringTheDeletionStaysWhole() throws {
        let url = try makeStore()
        try insertOrphans(7, into: ModelContainer.open(at: url))
        let container = try ModelContainer.open(at: url)
        let lockURL = directory.appending(path: "store.lock")
        let epochURL = directory.appending(path: "epoch.json")
        var captured: Set<UUID> = []

        try HistoryEraser.deleteAll(in: container, batchSize: 3, lockURL: lockURL, epochURL: epochURL, afterBatch: {
            guard captured.isEmpty else { return }
            let context = ModelContext(container)
            let group = RecordGroup()
            group.host = "later-\(UUID().uuidString)"
            for record in group.records {
                record.request.data = Data("request".utf8)
                record.response.data = Data("response".utf8)
            }
            captured = Set(group.records.map(\.id))
            context.insert(group)
            try context.save()
        })

        XCTAssertEqual(captured.count, 4)
        let kept = try ModelContext(container).fetch(FetchDescriptor<Record>())
        XCTAssertEqual(Set(kept.map(\.id)), captured)
        for record in kept {
            XCTAssertEqual(record.request.data, Data("request".utf8))
            XCTAssertEqual(record.response.data, Data("response".utf8))
        }
        XCTAssertEqual(try count(HTTP.Request.self, in: container), 4)
        XCTAssertEqual(try count(HTTP.Response.self, in: container), 4)
    }

    func testAFailedSaveOfAnOrphanSweepIsRolledBack() throws {
        let url = directory.appending(path: "history.sqlite")
        try insertOrphans(3, into: ModelContainer.open(at: url))
        let container = try ModelContainer.open(at: url)
        let lockURL = directory.appending(path: "store.lock")
        let epochURL = directory.appending(path: "epoch.json")

        XCTAssertThrowsError(try HistoryEraser.deleteAll(in: container, lockURL: lockURL, epochURL: epochURL, save: {
            guard $0.deletedModelsArray.isEmpty else { throw SaveFailure() }
            try $0.save()
        })) {
            XCTAssertTrue($0 is SaveFailure)
        }
        XCTAssertEqual(try count(HTTP.Request.self, in: container), 3)
        XCTAssertEqual(try count(HTTP.Response.self, in: container), 3)

        try HistoryEraser.deleteAll(in: container, lockURL: lockURL, epochURL: epochURL)

        XCTAssertEqual(try count(HTTP.Request.self, in: container), 0)
        XCTAssertEqual(try count(HTTP.Response.self, in: container), 0)
    }
}
