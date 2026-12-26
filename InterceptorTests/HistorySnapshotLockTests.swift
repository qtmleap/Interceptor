//
//  HistorySnapshotLockTests.swift
//  InterceptorTests
//
//  History screens copy records only under the history lock, so a clear or a pruning cannot invalidate one mid-read.
//

@testable import Interceptor
@testable import Mudmouth
import os
import SwiftData
import XCTest

final class HistorySnapshotLockTests: XCTestCase {
    private var directory: URL!
    private var storeURL: URL!
    private var lockURL: URL!
    private var container: ModelContainer!

    override func setUpWithError() throws {
        directory = URL.temporaryDirectory.appending(path: "Snapshot-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        storeURL = directory.appending(path: "history.sqlite")
        lockURL = directory.appending(path: "store.lock")
        container = try ModelContainer.open(at: storeURL)
    }

    override func tearDownWithError() throws {
        container = nil
        try FileManager.default.removeItem(at: directory)
    }

    /// The preview group is the only public way to build related models. Every other record has no copied status, as
    /// records of older versions.
    @discardableResult
    private func insert(groups: Int, into container: ModelContainer) throws -> [String] {
        let context = ModelContext(container)
        let hosts = (0 ..< groups).map { _ in "group-\(UUID().uuidString)" }
        for host in hosts {
            let group = RecordGroup()
            group.host = host
            for (index, record) in group.records.enumerated() {
                record.response.data = Data("body".utf8)
                if index.isMultiple(of: 2) {
                    record.cachedStatusCode = nil
                    record.cachedStatusPhrase = nil
                }
            }
            context.insert(group)
        }
        try context.save()
        return hosts
    }

    private func assertLockTimeout(_ load: () throws -> Void, file: StaticString = #filePath, line: UInt = #line) {
        let started = ContinuousClock.now
        XCTAssertThrowsError(try load(), file: file, line: line) {
            XCTAssertEqual($0 as? SharedStoreLockError, .lockTimeout, file: file, line: line)
        }
        XCTAssertGreaterThanOrEqual(ContinuousClock.now - started, .milliseconds(200), file: file, line: line)
        XCTAssertLessThan(ContinuousClock.now - started, .seconds(4), file: file, line: line)
    }

    func testEveryLoadGivesUpOnALockThatStaysTaken() throws {
        let host = try insert(groups: 1, into: container)[0]
        let id = try XCTUnwrap(ModelContext(container).fetch(FetchDescriptor<Record>()).first?.id)
        try holdLock(at: lockURL)

        assertLockTimeout {
            _ = try RecordDetail.load(id: id, in: container, lockURL: lockURL, lockTimeout: 0.2)
        }
        assertLockTimeout {
            _ = try RecordSummary.load(host: host, in: container, lockURL: lockURL, lockTimeout: 0.2)
        }
        assertLockTimeout {
            _ = try HostSummary.load(in: container, lockURL: lockURL, lockTimeout: 0.2)
        }
    }

    /// The deletion keeps the lock while the load starts, so the load must read what is left after it.
    func testALoadWaitsForADeletionInProgressAndThenFindsNothing() throws {
        try insert(groups: 1, into: container)
        let id = try XCTUnwrap(ModelContext(container).fetch(FetchDescriptor<Record>()).first?.id)
        let other = try ModelContainer.open(at: storeURL)
        let (container, lockURL): (ModelContainer, URL) = (container, lockURL)
        let load = DispatchGroup()
        let outcome = OSAllocatedUnfairLock<Result<RecordDetail?, any Error>?>(initialState: nil)

        try SharedStoreLock.withLock(lockURL: lockURL) {
            DispatchQueue.global(qos: .userInitiated).async(group: load) {
                let result = Result { try RecordDetail.load(id: id, in: container, lockURL: lockURL) }
                outcome.withLock { $0 = result }
            }
            XCTAssertEqual(load.wait(timeout: .now() + 0.3), .timedOut, "Nothing is read while the lock is held")
            let context = ModelContext(other)
            for record in try context.fetch(FetchDescriptor<Record>()) {
                context.delete(record)
            }
            try context.save()
        }

        XCTAssertEqual(load.wait(timeout: .now() + 5), .success)
        XCTAssertNil(try XCTUnwrap(outcome.withLock { $0 }).get())
    }

    /// The tunnel waits for the lock by looking for it every 10 ms, and gives up after a while. With batches that are
    /// slow to save, it only gets in when the deletion leaves the lock free for longer than that.
    func testAWriterGetsTheLockBetweenTheBatchesOfADeletion() throws {
        try insert(groups: 20, into: container)
        let lockURL: URL = lockURL
        let epochURL = lockURL.appendingPathExtension("epoch")
        let other = try ModelContainer.open(at: storeURL)
        let started = DispatchSemaphore(value: 0)
        let deletion = DispatchGroup()
        let failure = OSAllocatedUnfairLock<(any Error)?>(initialState: nil)
        DispatchQueue.global(qos: .userInitiated).async(group: deletion) {
            do {
                // The production pause. The saves are slow while the lock is held, as large ones are.
                try HistoryEraser.deleteAll(in: other, batchSize: 2, lockURL: lockURL, epochURL: epochURL, save: {
                    started.signal()
                    usleep(20_000)
                    try $0.save()
                })
            } catch {
                failure.withLock { $0 = error }
            }
        }
        XCTAssertEqual(started.wait(timeout: .now() + 5), .success)

        var acquisitions = 0
        while deletion.wait(timeout: .now()) == .timedOut {
            // Far shorter than the deletion, which takes 40 batches of at least 20 ms.
            try SharedStoreLock.withLock(lockURL: lockURL, timeout: 0.5) {}
            acquisitions += 1
            usleep(30_000)
        }

        XCTAssertNil(failure.withLock { $0.map { "\($0)" } })
        XCTAssertGreaterThanOrEqual(acquisitions, 5)
        XCTAssertEqual(try ModelContext(container).fetchCount(FetchDescriptor<Record>()), 0)
    }

    /// Another open of the store stands in for the tunnel or for Clear History, which delete while a screen reads.
    func testLoadsDuringADeletionReturnWholeCopiesOrNothing() throws {
        let other = try ModelContainer.open(at: storeURL)
        let lockURL: URL = lockURL
        let epochURL = lockURL.appendingPathExtension("epoch")

        for _ in 0 ..< 5 {
            let hosts = try insert(groups: 6, into: other)
            // In the order they are deleted, which is the order of the hosts.
            let oldestFirst = FetchDescriptor<Record>(sortBy: [SortDescriptor(\.capturedAt)])
            let ids = try ModelContext(container).fetch(oldestFirst).map(\.id)
            XCTAssertEqual(ids.count, 24)
            let deletion = DispatchGroup()
            let failure = OSAllocatedUnfairLock<(any Error)?>(initialState: nil)
            DispatchQueue.global(qos: .userInitiated).async(group: deletion) {
                do {
                    // Paused outside the lock, so that loads get in between the batches.
                    try HistoryEraser.deleteAll(
                        in: other, batchSize: 1, lockURL: lockURL, epochURL: epochURL, afterBatch: { usleep(2_000) },
                    )
                } catch {
                    failure.withLock { $0 = error }
                }
            }

            // Always reads what is about to be deleted.
            var next = 0
            repeat {
                if let detail = try RecordDetail.load(id: ids[next], in: container, lockURL: lockURL) {
                    XCTAssertEqual(detail.code, 200)
                    XCTAssertEqual(detail.responseBody?.data, Data("body".utf8))
                    XCTAssertFalse(detail.requestHeaders.isEmpty)
                } else {
                    next = min(next + 1, ids.count - 1)
                }
                let host = hosts[next * hosts.count / ids.count]
                let summaries = try RecordSummary.load(host: host, in: container, lockURL: lockURL)
                XCTAssertTrue(summaries.allSatisfy { $0.code == 200 && $0.phrase == "OK" })
                XCTAssertLessThanOrEqual(try HostSummary.load(in: container, lockURL: lockURL).count, hosts.count)
            } while deletion.wait(timeout: .now()) == .timedOut

            XCTAssertNil(failure.withLock { $0.map { "\($0)" } })
            XCTAssertNil(try RecordDetail.load(id: ids[0], in: container, lockURL: lockURL))
            XCTAssertTrue(try HostSummary.load(in: container, lockURL: lockURL).isEmpty)
        }
    }
}
