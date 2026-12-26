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

        try await tuberose.deleteToken(forHost: splatoon2)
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
        try await tuberose.deleteToken(forHost: splatoon2)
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

            try await tuberose.deleteToken(forHost: splatoon2)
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

        try await tuberose.deleteToken(forHost: splatoon2)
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
        try await tuberose.deleteToken(forHost: splatoon2)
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
            excluding: .init(records: [splatoon2: [record.id]]), lockURL: fixture.lockURL,
        )

        XCTAssertTrue(results.isEmpty)
    }

    // MARK: - Exchanges recorded after their token was deleted

    private func digests(_ fixture: TuberoseFixture) -> [String] {
        (fixture.consentStore.dictionary(forKey: "DeletedTokenDigests") as? [String: [String]])?[splatoon2] ?? []
    }

    func testAnExchangeRecordedAfterTheDeletionDoesNotRestoreTheDeletedToken() async throws {
        let fixture = try TuberoseFixture(testCase: self)
        try fixture.insertSplatoon2Record(session: "deleted")
        let tuberose = fixture.makeTuberose()
        try await tuberose.refreshTokensFromRecords()
        try await tuberose.deleteToken(forHost: splatoon2)
        try await tuberose.refreshTokensFromRecords()
        XCTAssertEqual(listedIDs(fixture)?.count, 1)
        XCTAssertEqual(digests(fixture), try [digest(of: "deleted")])

        // Captured before the deletion, and only now written by the tunnel.
        try fixture.insertSplatoon2Record(session: "deleted", capturedAt: .now.addingTimeInterval(10))
        let relaunched = fixture.makeTuberose()
        try await relaunched.refreshTokensFromRecords()

        XCTAssertEqual(accessTokens(relaunched), [])
        XCTAssertNil(fixture.storage.local[splatoon2])

        // Another token, in a record older than the late one, which must not hide it.
        try fixture.insertSplatoon2Record(session: "new", capturedAt: .now.addingTimeInterval(5))
        let again = fixture.makeTuberose()
        try await again.refreshTokensFromRecords()

        XCTAssertEqual(accessTokens(again), ["new"])
        XCTAssertEqual(fixture.storage.local[splatoon2]?.accessToken, "new")
    }

    func testADeletionWhileTheHistoryIsUnavailableStillBlocksTheDeletedToken() async throws {
        let fixture = try TuberoseFixture(testCase: self)
        try fixture.insertSplatoon2Record(session: "deleted")
        let tuberose = fixture.makeTuberose()
        try await tuberose.refreshTokensFromRecords()
        fixture.history.simulateStoreFailure()

        try await tuberose.deleteToken(forHost: splatoon2)
        await assertThrowsErrorAsync { try await tuberose.refreshTokensFromRecords() }
        XCTAssertNil(listedIDs(fixture))
        fixture.history.retry()
        await fixture.history.waitForOpen()
        try await tuberose.refreshTokensFromRecords()
        XCTAssertEqual(listedIDs(fixture)?.count, 1)

        try fixture.insertSplatoon2Record(session: "deleted", capturedAt: .now.addingTimeInterval(10))
        try await tuberose.refreshTokensFromRecords()

        XCTAssertEqual(accessTokens(tuberose), [])
        XCTAssertNil(fixture.storage.local[splatoon2])
        try fixture.insertSplatoon2Record(session: "new", capturedAt: .now.addingTimeInterval(20))
        try await tuberose.refreshTokensFromRecords()
        XCTAssertEqual(accessTokens(tuberose), ["new"])
    }

    /// Asked again when the result is stored, whatever the scan left out.
    func testADeletedTokenThatAScanStillReturnsIsNotStored() async throws {
        let fixture = try TuberoseFixture(testCase: self)
        fixture.storage.local[splatoon2] = try TokenFixture.token(host: splatoon2, accessToken: "deleted")
        let tuberose = fixture.makeTuberose()
        try await tuberose.deleteToken(forHost: splatoon2)
        try await tuberose.refreshTokensFromRecords()
        tuberose.scanTokens = { container, since, paths, _, lockURL in
            try TokenRecordScanner.scan(Tuberose.tokenHosts, in: container, after: since, paths: paths, lockURL: lockURL)
        }
        try fixture.insertSplatoon2Record(session: "deleted")

        try await tuberose.refreshTokensFromRecords()

        XCTAssertEqual(fixture.storage.writeCount, 0)
        XCTAssertEqual(accessTokens(tuberose), [])
    }

    func testATokenThatCouldNotBeDeletedIsNotRememberedAsDeleted() async throws {
        let fixture = try TuberoseFixture(testCase: self)
        fixture.storage.local[splatoon2] = try TokenFixture.token(host: splatoon2)
        fixture.storage.deleteErrorHosts = [splatoon2]
        let tuberose = fixture.makeTuberose()

        await assertThrowsErrorAsync { try await tuberose.deleteToken(forHost: splatoon2) }

        XCTAssertEqual(digests(fixture), [])
    }

    func testOnlyTheLatestDigestsAreKept() async throws {
        let fixture = try TuberoseFixture(testCase: self)
        let tuberose = fixture.makeTuberose()
        let count = Tuberose.maxDeletedDigestsPerHost + 5

        for index in 0 ..< count {
            fixture.storage.local[splatoon2] = try TokenFixture.token(host: splatoon2, accessToken: "\(index)")
            try await tuberose.deleteToken(forHost: splatoon2)
        }

        XCTAssertEqual(digests(fixture), try (5 ..< count).map { try digest(of: "\($0)") })
    }

    /// The server lets a session cookie be used again, so only the `X-GameWebToken` sent with it is new.
    func testAReusedSessionCookieIsTakenAgainOnlyWithANewGameWebToken() async throws {
        let sessions = [
            (host: splatoon2, cookie: "iksm_session=reused"),
            (host: "app.smashbros.nintendo.net", cookie: "super_smash_session=reused"),
        ]
        for (host, cookie) in sessions {
            let fixture = try TuberoseFixture(testCase: self)
            try fixture.insertSessionRecord(host: host, cookie: cookie)
            let tuberose = fixture.makeTuberose()
            try await tuberose.refreshTokensFromRecords()
            try await tuberose.deleteToken(forHost: host)
            try await tuberose.refreshTokensFromRecords()

            // Captured before the deletion, and only now written by the tunnel.
            try fixture.insertSessionRecord(host: host, cookie: cookie, capturedAt: .now.addingTimeInterval(10))
            try await tuberose.refreshTokensFromRecords()

            XCTAssertEqual(accessTokens(tuberose), [], host)
            XCTAssertNil(fixture.storage.local[host], host)

            try fixture.insertSessionRecord(host: host, cookie: cookie, signature: "ZGVm", capturedAt: .now.addingTimeInterval(20))
            let relaunched = fixture.makeTuberose()
            try await relaunched.refreshTokensFromRecords()

            XCTAssertEqual(accessTokens(relaunched), ["reused"], host)
            XCTAssertEqual(fixture.storage.local[host]?.gtoken.signature, "ZGVm", host)
        }
    }

    /// Digests of bullet tokens remembered by an earlier build keep matching.
    func testABulletTokenIsDigestedOnItsOwn() throws {
        let digests = try ["YWJj", "ZGVm"].map { signature in
            try TokenRecordScanner.digest(of: AccessToken(
                contentId: .SP3, host: "api.lp1.av5ja.srv.nintendo.net",
                gtoken: TokenFixture.gameWebToken(signature: signature), accessToken: "abc",
            ))
        }

        // SHA-256 of "abc".
        XCTAssertEqual(digests, Array(repeating: "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad", count: 2))
    }

    private func digest(of accessToken: String) throws -> String {
        try TokenRecordScanner.digest(of: TokenFixture.token(host: splatoon2, accessToken: accessToken))
    }
}
