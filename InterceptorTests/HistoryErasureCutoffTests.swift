//
//  HistoryErasureCutoffTests.swift
//  InterceptorTests
//
//  An exchange still waiting to be saved when the history is deleted does not appear afterwards.
//

@testable import Interceptor
@testable import Mudmouth
import NIOHTTP1
import os
import SwiftData
import XCTest

@MainActor
final class HistoryErasureCutoffTests: XCTestCase {
    private var directory: URL!

    private var lockURL: URL {
        directory.appending(path: "store.lock")
    }

    private var epochURL: URL {
        directory.appending(path: "epoch.json")
    }

    override func setUp() async throws {
        directory = URL.temporaryDirectory.appending(path: "Cutoff-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: directory)
    }

    private var isLockHeld: Bool {
        do {
            try SharedStoreLock.withLock(lockURL: lockURL, timeout: 0) {}
            return false
        } catch {
            return true
        }
    }

    private func insertGroup(into container: ModelContainer) throws {
        let context = ModelContext(container)
        let group = RecordGroup()
        group.host = "group-\(UUID().uuidString)"
        context.insert(group)
        try context.save()
    }

    private func recordCount(in container: ModelContainer) throws -> Int {
        try ModelContext(container).fetchCount(FetchDescriptor<Record>())
    }

    func testTheEpochAdvancesUnderTheLockBeforeAnythingIsDeleted() throws {
        let container = try ModelContainer.open(at: directory.appending(path: "history.sqlite"))
        try insertGroup(into: container)
        let previous = try HistoryErasureEpoch.advance(epochURL: epochURL)
        var observed: [(epoch: String?, isLocked: Bool, deletions: Int)] = []

        try HistoryEraser.deleteAll(in: container, lockURL: lockURL, epochURL: epochURL, save: { context in
            try observed.append((HistoryErasureEpoch.current(epochURL: self.epochURL), self.isLockHeld, context.deletedModelsArray.count))
            try context.save()
        })

        // The first transaction is the one that looks up what to delete.
        let first = try XCTUnwrap(observed.first)
        XCTAssertNotNil(first.epoch)
        XCTAssertNotEqual(first.epoch, previous)
        XCTAssertTrue(first.isLocked)
        XCTAssertEqual(first.deletions, 0)
        XCTAssertEqual(try HistoryErasureEpoch.current(epochURL: epochURL), first.epoch, "Once per deletion")
        XCTAssertEqual(try recordCount(in: container), 0)
    }

    func testNothingIsDeletedWhenTheEpochCannotAdvance() throws {
        let container = try ModelContainer.open(at: directory.appending(path: "history.sqlite"))
        try insertGroup(into: container)
        let recorded = try recordCount(in: container)
        let unwritable = directory.appending(path: "missing/epoch.json")

        XCTAssertThrowsError(try HistoryEraser.deleteAll(in: container, lockURL: lockURL, epochURL: unwritable))

        XCTAssertEqual(try recordCount(in: container), recorded)
    }

    /// Enqueues one exchange as the tunnel does. The result is awaited with the returned expectation.
    private func enqueue(_ path: String, in store: RecordStore) -> (saved: XCTestExpectation, id: () -> UUID?) {
        let message = HTTP.MessageContainer(
            request: .init(head: .init(version: .http1_1, method: .GET, uri: path, headers: ["Host": "example.com"])),
            response: .init(head: .init(version: .http1_1, status: .ok)),
        )
        let saved = expectation(description: path)
        let result = OSAllocatedUnfairLock<UUID?>(initialState: nil)
        store.enqueue(message, isConsentGranted: { true }, completion: { id in
            result.withLock { $0 = id }
            saved.fulfill()
        })
        return (saved, { result.withLock { $0 } })
    }

    func testAnExchangeQueuedBeforeADeletionIsDroppedAndALaterOneIsSaved() async throws {
        let url = directory.appending(path: "history.sqlite")
        // Two containers, as the app and the tunnel have.
        let app = try ModelContainer.open(at: url)
        let tunnel = try ModelContainer.open(at: url)
        let suite = "InterceptorTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { UserDefaults().removePersistentDomain(forName: suite) }
        let store = RecordStore(container: tunnel, defaults: defaults, lockURL: lockURL, epochURL: epochURL)
        let first = enqueue("/saved", in: store)
        await fulfillment(of: [first.saved], timeout: 10)
        XCTAssertNotNil(first.id())

        store.writer.queue.suspend()
        let queued = enqueue("/queued", in: store)
        let deletion = Result { try HistoryEraser.deleteAll(in: app, lockURL: lockURL, epochURL: epochURL) }
        store.writer.queue.resume()
        try deletion.get()
        await fulfillment(of: [queued.saved], timeout: 10)

        XCTAssertNil(queued.id())
        XCTAssertEqual(try recordCount(in: app), 0)

        let later = enqueue("/after", in: store)
        await fulfillment(of: [later.saved], timeout: 10)

        XCTAssertNotNil(later.id())
        XCTAssertEqual(try ModelContext(app).fetch(FetchDescriptor<Record>()).map(\.path), ["/after"])
    }
}
