//
//  TokenRecordScannerTests.swift
//  InterceptorTests
//
//  Scanning reads models only under the history lock, so a clear or a pruning cannot invalidate one mid-read.
//

import Foundation
@testable import Interceptor
@testable import Mudmouth
import os
import SwiftData
import XCTest

final class TokenRecordScannerTests: XCTestCase {
    private let host = "app.splatoon2.nintendo.net"
    private var directory: URL!
    private var storeURL: URL!
    private var lockURL: URL!
    private var container: ModelContainer!

    override func setUpWithError() throws {
        directory = URL.temporaryDirectory.appending(path: "Scanner-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        storeURL = directory.appending(path: "history.sqlite")
        lockURL = directory.appending(path: "store.lock")
        container = try ModelContainer.open(at: storeURL)
    }

    override func tearDownWithError() throws {
        container = nil
        try FileManager.default.removeItem(at: directory)
    }

    /// One record a second apart, the first being the newest. Only the one at `tokenAt` holds a token.
    private func insert(_ count: Int, tokenAt: Int? = nil) throws {
        let context = ModelContext(container)
        for index in 0 ..< count {
            let group = RecordGroup()
            group.host = "group-\(UUID().uuidString)"
            let record = try XCTUnwrap(group.records.first)
            group.records = [record]
            record.capturedAt = Date(timeIntervalSince1970: 1_750_000_000 - Double(index))
            record.request.host = host
            if index == tokenAt {
                record.request.header = try JSONSerialization.data(withJSONObject: [
                    "Cookie": "iksm_session=found", "X-GameWebToken": TokenFixture.gameWebToken(),
                ])
            }
            context.insert(group)
        }
        try context.save()
    }

    private func scan(lockTimeout: TimeInterval = 5, afterPage: () throws -> Void = {}) throws -> [TokenRecordScanner.Result] {
        try TokenRecordScanner.scan(
            [host], in: container, after: [:], paths: [:], lockURL: lockURL, lockTimeout: lockTimeout, afterPage: afterPage,
        )
    }

    func testATokenBeyondTheFirstPageIsFound() throws {
        try insert(25, tokenAt: 22)
        var pages = 0

        let result = try XCTUnwrap(scan { pages += 1 }.first)

        XCTAssertEqual(result.match?.token.accessToken, "found")
        XCTAssertEqual(result.newest, Date(timeIntervalSince1970: 1_750_000_000))
        XCTAssertEqual(pages, 3)
    }

    func testNoMoreThanTheNewestRecordsAreSearched() throws {
        try insert(TokenRecordScanner.maxRecords + 5, tokenAt: TokenRecordScanner.maxRecords)
        var pages = 0

        let result = try XCTUnwrap(scan { pages += 1 }.first)

        XCTAssertNil(result.match)
        XCTAssertEqual(pages, TokenRecordScanner.maxRecords / TokenRecordScanner.pageSize)
    }

    /// Another open of the store stands in for the tunnel. The token is on a page that is not read yet.
    func testRecordsClearedBetweenPagesAreSkipped() throws {
        try insert(32, tokenAt: 31)
        let other = try ModelContainer.open(at: storeURL)
        var pages = 0

        let result = try XCTUnwrap(scan {
            pages += 1
            guard pages == 1 else { return }
            // Takes the same lock, so this only returns because it is released between pages.
            try HistoryEraser.deleteAll(
                in: other, batchSize: 5, lockURL: lockURL, epochURL: lockURL.appendingPathExtension("epoch"),
            )
        }.first)

        XCTAssertNil(result.match)
        XCTAssertEqual(pages, 4)
        XCTAssertEqual(try ModelContext(other).fetchCount(FetchDescriptor<Record>()), 0)
        XCTAssertTrue(try scan().isEmpty)
    }

    func testRecordsPrunedBetweenPagesDoNotShiftTheOnesStillToRead() throws {
        try insert(30, tokenAt: 15)
        var pages = 0

        let result = try XCTUnwrap(scan {
            pages += 1
            guard pages == 1 else { return }
            try SharedStoreLock.withLock(lockURL: lockURL) {
                let context = ModelContext(container)
                var newest = FetchDescriptor<Record>(sortBy: [SortDescriptor(\Record.capturedAt, order: .reverse)])
                newest.fetchLimit = 10
                for record in try context.fetch(newest) {
                    context.delete(record)
                }
                try context.save()
            }
        }.first)

        XCTAssertEqual(result.match?.token.accessToken, "found")
    }

    func testAScanThatCannotTakeTheLockThrowsRatherThanReportNoToken() throws {
        try insert(1, tokenAt: 0)
        try holdLock(at: lockURL)

        XCTAssertThrowsError(try scan(lockTimeout: 0.2)) {
            XCTAssertEqual($0 as? SharedStoreLockError, .lockTimeout)
        }
    }

    @MainActor
    func testARefreshScansUnderTheLockOfTheHistory() async throws {
        let fixture = try TuberoseFixture(testCase: self)
        let tuberose = fixture.makeTuberose()
        let lockURLs = OSAllocatedUnfairLock<[URL?]>(initialState: [])
        tuberose.scanTokens = { _, _, _, _, lockURL in
            lockURLs.withLock { $0.append(lockURL) }
            return []
        }

        try await tuberose.refreshTokensFromRecords()

        XCTAssertEqual(lockURLs.withLock { $0 }, [fixture.lockURL])
    }
}
