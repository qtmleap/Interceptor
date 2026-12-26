//
//  TuberoseLifecycleTests.swift
//  InterceptorTests
//
//  Covers [UT-P0-1] default hosts, [UT-P0-2] consent lifecycle and [UT-P0-3] deletion.
//

import Foundation
@testable import Interceptor
@testable import Mudmouth
import SwiftData
import XCTest

@MainActor
final class TuberoseLifecycleTests: XCTestCase {
    fileprivate let splatoon2 = "app.splatoon2.nintendo.net"
    fileprivate let splatoon3 = "api.lp1.av5ja.srv.nintendo.net"
    private let smash = "app.smashbros.nintendo.net"

    // MARK: - [UT-P0-1] Default hosts

    func testDefaultHostsAreUniqueAndUsedByDefault() throws {
        let hosts = SSLProxyingListStore.defaultOptions.map(\.host)
        XCTAssertFalse(hosts.isEmpty)
        XCTAssertEqual(Set(hosts).count, hosts.count, "Hosts must be unique")
        XCTAssertNoThrow(try CaptureHostList.enabledTargets(in: SSLProxyingListStore.defaultOptions))

        let tuberose = try TuberoseFixture(testCase: self, consented: false).makeTuberose()
        XCTAssertEqual(tuberose.options.map(\.host), hosts)
    }

    func testTokenHostsAreCapturedAndAccountHostsAreNot() {
        let hosts = SSLProxyingListStore.defaultOptions.map(\.host)
        XCTAssertEqual(Set(Tuberose.tokenHosts), [splatoon2, splatoon3, smash])
        XCTAssertTrue(Set(Tuberose.tokenHosts).isSubset(of: hosts))
        // Login traffic must not be captured by default.
        for host in ["accounts.nintendo.com", "api.accounts.nintendo.com"] {
            XCTAssertFalse(hosts.contains(host), host)
        }
    }

    // MARK: - [UT-P0-2] Consent lifecycle

    func testUnconsentedInitNeverTouchesStorage() async throws {
        let fixture = try TuberoseFixture(testCase: self, consented: false)
        fixture.storage.local[splatoon2] = try TokenFixture.token(host: splatoon2)
        fixture.storage.legacy[splatoon3] = try TokenFixture.token(host: splatoon3)

        let tuberose = fixture.makeTuberose()

        XCTAssertTrue(tuberose.tokens.isEmpty)
        await assertThrowsErrorAsync { try await tuberose.refreshTokensFromRecords(in: fixture.context) } verify: {
            XCTAssertTrue($0 is CaptureAuthorization.Failure)
        }
        XCTAssertEqual(fixture.storage.readCount, 0)
        XCTAssertEqual(fixture.storage.legacyReadCount, 0)
        XCTAssertEqual(fixture.storage.writeCount, 0)
    }

    func testConsentedInitLoadsLocalAndMigratesLegacyWithoutDeletingIt() async throws {
        let fixture = try TuberoseFixture(testCase: self)
        let local = try TokenFixture.token(host: splatoon2, accessToken: "local")
        let staleLegacy = try TokenFixture.token(host: splatoon2, accessToken: "stale-legacy")
        let legacy = try TokenFixture.token(host: splatoon3, accessToken: "legacy")
        fixture.storage.local[splatoon2] = local
        fixture.storage.legacy = [splatoon2: staleLegacy, splatoon3: legacy]

        let tuberose = await fixture.makeLoadedTuberose()

        XCTAssertEqual(tuberose.tokens, [legacy, local], "Tokens follow the default host order")
        XCTAssertEqual(fixture.storage.local, [splatoon2: local, splatoon3: legacy])
        XCTAssertEqual(fixture.storage.legacy, [splatoon2: staleLegacy, splatoon3: legacy])
        XCTAssertEqual(fixture.storage.writeCount, 1, "Only the legacy token is copied")
        XCTAssertEqual(fixture.storage.deleteCount, 0)

        // The migrated copy is now local, so a relaunch must not write again.
        let relaunched = await fixture.makeLoadedTuberose()
        XCTAssertEqual(relaunched.tokens, [legacy, local])
        XCTAssertEqual(fixture.storage.writeCount, 1)
    }

    func testUnreadableLocalTokenIsNotReplacedByLegacyData() async throws {
        let fixture = try TuberoseFixture(testCase: self)
        fixture.storage.legacy[splatoon2] = try TokenFixture.token(host: splatoon2)
        fixture.storage.readErrorHosts = [splatoon2]

        let tuberose = await fixture.makeLoadedTuberose()

        XCTAssertTrue(tuberose.tokens.isEmpty)
        XCTAssertEqual(tuberose.tokenRefreshError, TokenStorageUnreadable().localizedDescription)
        XCTAssertEqual(fixture.storage.writeCount, 0)
    }

    func testGrantingConsentLoadsStoredTokens() async throws {
        let fixture = try TuberoseFixture(testCase: self, consented: false)
        let stored = try TokenFixture.token(host: splatoon2)
        fixture.storage.local[splatoon2] = stored
        let tuberose = fixture.makeTuberose(observeLifecycle: true)
        XCTAssertTrue(tuberose.tokens.isEmpty)

        CaptureAuthorization.grant(in: fixture.consentStore)

        let deadline = Date.now.addingTimeInterval(5)
        while tuberose.tokens.isEmpty, Date.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(tuberose.tokens, [stored])
    }

    func testWithdrawRevokesInjectedConsentAndClearsState() async throws {
        let fixture = try TuberoseFixture(testCase: self)
        fixture.storage.local[splatoon2] = try TokenFixture.token(host: splatoon2)
        let tuberose = await fixture.makeLoadedTuberose()
        tuberose.activateOnForeground = true
        XCTAssertEqual(tuberose.tokens.count, 1)
        XCTAssertTrue(fixture.preferences.bool(forKey: "ACTIVATE_ON_FOREGROUND"))

        await tuberose.withdrawCaptureConsentAndWait {}

        XCTAssertFalse(CaptureAuthorization.isGranted(in: fixture.consentStore))
        XCTAssertTrue(tuberose.tokens.isEmpty)
        XCTAssertFalse(tuberose.activateOnForeground)
        XCTAssertFalse(fixture.preferences.bool(forKey: "ACTIVATE_ON_FOREGROUND"))
        XCTAssertEqual(fixture.storage.deleteCount, 0, "Withdrawal hides tokens; deletion is a separate choice")
        await assertThrowsErrorAsync { try await tuberose.refreshTokensFromRecords(in: fixture.context) }

        // Withdrawing twice, with nothing running, is a clean no-op.
        await tuberose.withdrawCaptureConsentAndWait {}
        XCTAssertFalse(CaptureAuthorization.isGranted(in: fixture.consentStore))
    }

    /// The certificate server watches the shared consent, so this test must use the shared store.
    func testWithdrawClosesRunningCertificateServer() async throws {
        #if !targetEnvironment(simulator)
        throw XCTSkip("Shared X509Proxy withdrawal test is restricted to Simulator.")
        #endif
        let shared = CaptureAuthorization.defaults
        let original = shared.object(forKey: CaptureAuthorization.key)
        let proxy = X509Proxy.default
        defer {
            try? proxy.stop()
            shared.set(original, forKey: CaptureAuthorization.key)
        }
        CaptureAuthorization.grant()
        _ = await Mudmouth.default.reloadCAIdentityIfNeeded()
        try proxy.stop()
        try proxy.start()
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 2
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let (_, response) = try await session.data(from: proxy.url)
        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200)

        let fixture = try TuberoseFixture(testCase: self)
        await fixture.makeTuberose(consentStore: shared).withdrawCaptureConsentAndWait {}

        XCTAssertFalse(CaptureAuthorization.isGranted)
        var isClosed = false
        let deadline = Date.now.addingTimeInterval(5)
        while !isClosed, Date.now < deadline {
            do {
                _ = try await session.data(from: proxy.url)
                try await Task.sleep(for: .milliseconds(100))
            } catch let error as URLError {
                isClosed = error.code == .cannotConnectToHost
            }
        }
        XCTAssertTrue(isClosed, "Certificate listener must close after withdrawal")
    }

    // MARK: - [UT-P0-3] Deletion

    func testDeleteTokenRemovesOnlyTargetAndStaysDeleted() async throws {
        let fixture = try TuberoseFixture(testCase: self)
        let kept = try TokenFixture.token(host: splatoon3)
        let deleted = try TokenFixture.token(host: splatoon2)
        fixture.storage.local = [splatoon3: kept, splatoon2: deleted]
        fixture.storage.legacy = [splatoon2: deleted]
        try fixture.insertSplatoon2Record(session: "before-deletion", capturedAt: .now.addingTimeInterval(-60))
        let tuberose = await fixture.makeLoadedTuberose()

        try await tuberose.deleteToken(forHost: splatoon2)

        XCTAssertEqual(tuberose.tokens, [kept])
        XCTAssertEqual(fixture.storage.local, [splatoon3: kept])
        XCTAssertEqual(fixture.storage.deleteCount, 1)
        // Neither an older record nor the synced copy may bring it back.
        try await tuberose.refreshTokensFromRecords(in: fixture.context)
        XCTAssertEqual(tuberose.tokens, [kept])
        let relaunched = await fixture.makeLoadedTuberose()
        XCTAssertEqual(relaunched.tokens, [kept])
        XCTAssertEqual(fixture.storage.legacy, [splatoon2: deleted])
    }

    func testClearAllStoredTokensRemovesDefaultAndUserAddedHosts() async throws {
        let fixture = try TuberoseFixture(testCase: self)
        let defaults = SSLProxyingListStore.defaultOptions.map(\.host)
        let added = "added.example.com"
        let tuberose = fixture.makeTuberose()
        try tuberose.store.add(added)
        // A default host the user removed must still be cleared.
        tuberose.store.delete(at: [0])
        for host in defaults + [added] {
            fixture.storage.local[host] = try TokenFixture.token(host: host)
        }

        try await tuberose.clearAllStoredTokens()

        XCTAssertTrue(tuberose.tokens.isEmpty)
        XCTAssertTrue(fixture.storage.local.isEmpty)
        XCTAssertEqual(fixture.storage.deleteCount, defaults.count + 1, "Each host is deleted once")
    }

    func testRemovingHostFromListKeepsItsStoredToken() async throws {
        let fixture = try TuberoseFixture(testCase: self)
        let stored = try TokenFixture.token(host: splatoon3)
        fixture.storage.local[splatoon3] = stored
        let tuberose = fixture.makeTuberose()
        let index = try XCTUnwrap(tuberose.options.firstIndex { $0.host == splatoon3 })

        tuberose.store.delete(at: [index])
        try await tuberose.refreshTokensFromRecords(in: fixture.context)

        XCTAssertFalse(tuberose.options.contains { $0.host == splatoon3 })
        XCTAssertEqual(tuberose.tokens, [stored])
    }

    func testClearAllCapturedDataDeletesHistoryAndTokens() async throws {
        let fixture = try TuberoseFixture(testCase: self)
        fixture.storage.local[splatoon2] = try TokenFixture.token(host: splatoon2)
        try fixture.insertSplatoon2Record(session: "one")
        try fixture.insertSplatoon2Record(session: "two")
        XCTAssertEqual(try fixture.context.fetchCount(FetchDescriptor<RecordGroup>()), 2)
        XCTAssertGreaterThanOrEqual(try fixture.context.fetchCount(FetchDescriptor<Record>()), 2)
        let tuberose = fixture.makeTuberose()

        try await tuberose.clearAllCapturedData(in: fixture.context)

        // A separate context proves the deletion was saved rather than left pending.
        let verification = ModelContext(fixture.container)
        XCTAssertEqual(try verification.fetchCount(FetchDescriptor<RecordGroup>()), 0)
        XCTAssertEqual(try verification.fetchCount(FetchDescriptor<Record>()), 0)
        XCTAssertEqual(try verification.fetchCount(FetchDescriptor<HTTP.Request>()), 0)
        XCTAssertEqual(try verification.fetchCount(FetchDescriptor<HTTP.Response>()), 0)
        XCTAssertTrue(tuberose.tokens.isEmpty)
        XCTAssertTrue(fixture.storage.local.isEmpty)
    }

    func testClearAllHistoryDeletesHistoryAndKeepsTokens() async throws {
        let fixture = try TuberoseFixture(testCase: self)
        let stored = try TokenFixture.token(host: splatoon2)
        fixture.storage.local[splatoon2] = stored
        try fixture.insertSplatoon2Record(session: "one")
        let tuberose = await fixture.makeLoadedTuberose()

        try await tuberose.clearAllHistory(in: fixture.context)

        // The context behind the views must see a deletion made on another one.
        XCTAssertEqual(try fixture.context.fetchCount(FetchDescriptor<RecordGroup>()), 0)
        XCTAssertEqual(try fixture.context.fetchCount(FetchDescriptor<Record>()), 0)
        let verification = ModelContext(fixture.container)
        XCTAssertEqual(try verification.fetchCount(FetchDescriptor<RecordGroup>()), 0)
        XCTAssertEqual(try verification.fetchCount(FetchDescriptor<Record>()), 0)
        XCTAssertEqual(try verification.fetchCount(FetchDescriptor<HTTP.Request>()), 0)
        XCTAssertEqual(try verification.fetchCount(FetchDescriptor<HTTP.Response>()), 0)
        XCTAssertEqual(tuberose.tokens, [stored])
        XCTAssertEqual(fixture.storage.deleteCount, 0)
        XCTAssertEqual(fixture.failures.clears, 1)
    }

    func testDeletionFailuresPropagateAfterTryingEveryHost() async throws {
        let fixture = try TuberoseFixture(testCase: self)
        let stuck = try TokenFixture.token(host: splatoon3)
        fixture.storage.local = try [
            splatoon3: stuck,
            splatoon2: TokenFixture.token(host: splatoon2),
            smash: TokenFixture.token(host: smash),
        ]
        fixture.storage.deleteErrorHosts = [splatoon3]
        let tuberose = await fixture.makeLoadedTuberose()

        await assertThrowsErrorAsync { try await tuberose.deleteToken(forHost: splatoon3) } verify: {
            XCTAssertEqual($0 as? MockTokenStorage.Failure, .delete)
        }
        XCTAssertEqual(tuberose.tokens.count, 3, "A failed deletion must not look successful")

        await assertThrowsErrorAsync { try await tuberose.clearAllStoredTokens() } verify: {
            XCTAssertEqual($0 as? MockTokenStorage.Failure, .delete)
        }
        XCTAssertEqual(tuberose.tokens, [stuck], "Later hosts are still deleted")
        XCTAssertEqual(fixture.storage.local, [splatoon3: stuck])

        await assertThrowsErrorAsync { try await tuberose.clearAllCapturedData(in: fixture.context) } verify: {
            let failures = ($0 as? DataErasureFailure)?.failures
            XCTAssertEqual(failures?.map(\.part), [.tokens])
            XCTAssertEqual(failures?.first?.error as? MockTokenStorage.Failure, .delete)
        }
        XCTAssertEqual(tuberose.tokens, [stuck])
    }

    func testClearAllCapturedDataStillDeletesTokensWhenHistoryCannotBeDeleted() async throws {
        let fixture = try TuberoseFixture(testCase: self)
        fixture.storage.local[splatoon2] = try TokenFixture.token(host: splatoon2)
        try fixture.insertSplatoon2Record(session: "one")
        fixture.diagnostics.record(PluginDiagnosticSubject(host: "a.example.com", pluginID: nil), .executed)
        let tuberose = fixture.makeTuberose()
        // The lock cannot be created in a directory that does not exist.
        tuberose.historyLockURL = URL.temporaryDirectory.appending(path: "missing-\(UUID().uuidString)/store.lock")

        await assertThrowsErrorAsync { try await tuberose.clearAllCapturedData(in: fixture.context) } verify: {
            XCTAssertEqual(($0 as? DataErasureFailure)?.failures.map(\.part), [.history])
        }

        XCTAssertGreaterThan(try fixture.context.fetchCount(FetchDescriptor<Record>()), 0)
        XCTAssertTrue(tuberose.tokens.isEmpty)
        XCTAssertTrue(fixture.storage.local.isEmpty)
        XCTAssertTrue(fixture.diagnostics.entries().isEmpty)
        XCTAssertEqual(fixture.failures.clears, 1, "Recent failures go even when the history cannot")
    }
}

/// Stored tokens that cannot be read.
extension TuberoseLifecycleTests {
    func testAnUnreadableHostDoesNotHideTheOthersAndARetryClearsTheError() async throws {
        let fixture = try TuberoseFixture(testCase: self)
        let unreadable = try TokenFixture.token(host: splatoon2)
        let readable = try TokenFixture.token(host: splatoon3)
        fixture.storage.local = [splatoon2: unreadable, splatoon3: readable]
        fixture.storage.readErrorHosts = [splatoon2]

        let tuberose = await fixture.makeLoadedTuberose()

        XCTAssertEqual(tuberose.tokens, [readable])
        XCTAssertNotNil(tuberose.tokenRefreshError)

        fixture.storage.readErrorHosts = []
        await tuberose.refreshTokens()

        XCTAssertEqual(tuberose.tokens, [readable, unreadable])
        XCTAssertNil(tuberose.tokenRefreshError)
    }
}
