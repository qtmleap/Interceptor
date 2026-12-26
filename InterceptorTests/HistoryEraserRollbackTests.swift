//
//  HistoryEraserRollbackTests.swift
//  InterceptorTests
//
//  A deletion that cannot be saved is rolled back and loses nothing.
//

@testable import Interceptor
@testable import Mudmouth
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
}
