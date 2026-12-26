//
//  TokenDeletionBoundaryTests.swift
//  InterceptorTests
//
//  A deleted token is not restored from the records it came from, whatever their clock says.
//

import Foundation
@testable import Interceptor
@testable import Mudmouth
import SwiftData
import XCTest

@MainActor
final class TokenDeletionBoundaryTests: XCTestCase {
    private let splatoon2 = "app.splatoon2.nintendo.net"

    private func listedIDs(_ fixture: TuberoseFixture) -> [String]? {
        (fixture.consentStore.dictionary(forKey: "ExcludedTokenRecordIDs") as? [String: [String]])?[splatoon2]
    }

    private func accessTokens(_ tuberose: Tuberose) -> [String] {
        tuberose.tokens.map(\.accessToken)
    }

    func testARecordFromTheFutureDoesNotRestoreADeletedTokenAfterARelaunch() async throws {
        let fixture = try TuberoseFixture(testCase: self)
        try fixture.insertSplatoon2Record(session: "future", capturedAt: .now.addingTimeInterval(86_400))
        let tuberose = fixture.makeTuberose()
        try await tuberose.refreshTokensFromRecords()
        XCTAssertEqual(accessTokens(tuberose), ["future"])

        try tuberose.deleteToken(forHost: splatoon2)
        let relaunched = fixture.makeTuberose()
        try await relaunched.refreshTokensFromRecords()

        XCTAssertEqual(accessTokens(relaunched), [])
        XCTAssertNil(fixture.storage.local[splatoon2])
        XCTAssertEqual(listedIDs(fixture)?.count, 1)

        // Captured with the clock back where it belongs, so earlier than the deleted one.
        try fixture.insertSplatoon2Record(session: "new")
        try await relaunched.refreshTokensFromRecords()

        XCTAssertEqual(accessTokens(relaunched), ["new"])
    }

    func testARunningAppTakesANewRecordOlderThanTheDeletedOne() async throws {
        let fixture = try TuberoseFixture(testCase: self)
        try fixture.insertSplatoon2Record(session: "future", capturedAt: .now.addingTimeInterval(86_400))
        let tuberose = fixture.makeTuberose()
        try await tuberose.refreshTokensFromRecords()
        try tuberose.deleteToken(forHost: splatoon2)
        try await tuberose.refreshTokensFromRecords()
        XCTAssertEqual(accessTokens(tuberose), [])

        try fixture.insertSplatoon2Record(session: "new", capturedAt: .now.addingTimeInterval(-86_400))
        try await tuberose.refreshTokensFromRecords()

        XCTAssertEqual(accessTokens(tuberose), ["new"])
    }

    func testAScanUnderWayAcrossADeletionIsNotApplied() async throws {
        for isScheduled in [false, true] {
            let fixture = try TuberoseFixture(testCase: self)
            try fixture.insertSplatoon2Record(session: "one")
            let tuberose = fixture.makeTuberose()
            let gate = MainActorGate()
            let scan = tuberose.scanTokens
            tuberose.scanTokens = { container, since, paths, excluded, lockURL in
                // Read before the deletion, and returned after it.
                let results = try TokenRecordScanner.scan(
                    Tuberose.tokenHosts, in: container, after: since, paths: paths, excluding: excluded, lockURL: lockURL,
                )
                await gate.wait()
                return results
            }
            let refresh = isScheduled ? tuberose.scheduleTokenRefresh() : Task { await tuberose.refreshTokens() }
            await gate.entered()

            try tuberose.deleteToken(forHost: splatoon2)
            XCTAssertNil(tuberose.tokenRefreshTask)
            gate.open()
            await refresh.value

            XCTAssertEqual(fixture.storage.writeCount, 0, "\(isScheduled)")
            XCTAssertEqual(accessTokens(tuberose), [], "\(isScheduled)")
            XCTAssertNil(tuberose.tokenRefreshError, "\(isScheduled)")
            tuberose.scanTokens = scan
            try await tuberose.refreshTokensFromRecords()
            XCTAssertEqual(accessTokens(tuberose), [], "\(isScheduled)")
        }
    }

    func testRecordsThatCouldNotBeListedAreListedBeforeTheNextScan() async throws {
        let fixture = try TuberoseFixture(testCase: self)
        try fixture.insertSplatoon2Record(session: "one")
        let tuberose = fixture.makeTuberose()
        try await tuberose.refreshTokensFromRecords()
        let held = URL.temporaryDirectory.appending(path: "held-\(UUID().uuidString).lock")
        try holdLock(at: held)
        tuberose.historyLockURL = held

        try tuberose.deleteToken(forHost: splatoon2)
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertNil(listedIDs(fixture))

        let relaunched = fixture.makeTuberose()
        try await relaunched.refreshTokensFromRecords()

        XCTAssertEqual(accessTokens(relaunched), [])
        XCTAssertEqual(listedIDs(fixture)?.count, 1)
    }

    /// As left by a version that kept only the date of a deletion.
    func testADeletionWithOnlyADateListsTheRecordsBeforeScanning() async throws {
        let fixture = try TuberoseFixture(testCase: self)
        fixture.consentStore.set([splatoon2: Date.now], forKey: "TokenDeletionDates")
        try fixture.insertSplatoon2Record(session: "future", capturedAt: .now.addingTimeInterval(86_400))
        let tuberose = fixture.makeTuberose()

        try await tuberose.refreshTokensFromRecords()

        XCTAssertEqual(accessTokens(tuberose), [])
        XCTAssertEqual(listedIDs(fixture)?.count, 1)
    }

    func testListedRecordsThatAreGoneAreForgotten() async throws {
        let fixture = try TuberoseFixture(testCase: self)
        try fixture.insertSplatoon2Record(session: "one")
        try fixture.insertSplatoon2Record(session: "two")
        let tuberose = fixture.makeTuberose()
        try tuberose.deleteToken(forHost: splatoon2)
        try await tuberose.refreshTokensFromRecords()
        XCTAssertEqual(listedIDs(fixture)?.count, 2)

        try await tuberose.clearAllHistory()
        try await tuberose.refreshTokensFromRecords()

        // Still an entry, so that what is captured from now on is not listed.
        XCTAssertEqual(listedIDs(fixture), [])
        try fixture.insertSplatoon2Record(session: "new")
        try await tuberose.refreshTokensFromRecords()
        XCTAssertEqual(accessTokens(tuberose), ["new"])
    }

    /// The token request is looked for beyond the newest records too, and the deleted ones are left out there as well.
    func testDeletedRecordsAreLeftOutOfTheSearchByPathToo() throws {
        let fixture = try TuberoseFixture(testCase: self)
        try fixture.insertSplatoon2Record(session: "one")
        let host = splatoon2
        let record = try XCTUnwrap(fixture.context.fetch(FetchDescriptor<Record>(predicate: #Predicate { $0.request.host == host })).first)

        let results = try TokenRecordScanner.scan(
            [splatoon2], in: fixture.container, after: [:], paths: [splatoon2: [record.path, String(record.path.prefix(2))]],
            excluding: [splatoon2: [record.id]], lockURL: fixture.lockURL,
        )

        XCTAssertTrue(results.isEmpty)
    }
}
