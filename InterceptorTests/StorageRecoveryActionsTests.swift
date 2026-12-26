//
//  StorageRecoveryActionsTests.swift
//  InterceptorTests
//
//  What stays possible while the history store cannot be opened.
//

@testable import Interceptor
@testable import Mudmouth
import NetworkExtension
import os
import SwiftData
import XCTest

@MainActor
final class StorageRecoveryActionsTests: XCTestCase {
    private struct StopFailure: Error {}
    private struct OpenFailure: Error {}

    private func recordOutcome(in fixture: TuberoseFixture) {
        fixture.diagnostics.record(PluginDiagnosticSubject(host: "a.example.com", pluginID: nil), .executed)
        fixture.diagnostics.flush()
        XCTAssertFalse(fixture.diagnostics.entries().isEmpty)
    }

    /// Puts a file where the directory of the diagnostics belongs.
    private func breakDiagnostics(of fixture: TuberoseFixture) throws {
        let directory = try XCTUnwrap(fixture.diagnostics.lockURL).deletingLastPathComponent()
        try? FileManager.default.removeItem(at: directory)
        try Data().write(to: directory)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
    }

    func testDiagnosticsAreDeletedWhileTheHistoryCannotBeOpened() async throws {
        let storage = HistoryStorage(open: { throw CocoaError(.fileReadCorruptFile) })
        await storage.waitForOpen()
        let fixture = try TuberoseFixture(testCase: self)
        let tuberose = fixture.makeTuberose()
        recordOutcome(in: fixture)

        try tuberose.diagnostics.clear()

        XCTAssertEqual(storage.state, .failed)
        XCTAssertTrue(fixture.diagnostics.entries().isEmpty)
        XCTAssertTrue(tuberose.isConsentGranted, "Deleting diagnostics does not withdraw consent")
    }

    func testWithdrawalRevokesConsentStopsCaptureAndErasesDiagnostics() async throws {
        let fixture = try TuberoseFixture(testCase: self)
        fixture.vpn.status = .connected
        let tuberose = fixture.makeTuberose(requestStop: { fixture.vpn.status = .disconnected })
        tuberose.activateOnForeground = true
        recordOutcome(in: fixture)
        var cancellations = 0

        let result = await tuberose.withdrawCaptureConsentAndWait { cancellations += 1 }

        XCTAssertTrue(result.isComplete)
        XCTAssertFalse(CaptureAuthorization.isGranted(in: fixture.consentStore))
        XCTAssertFalse(tuberose.activateOnForeground)
        XCTAssertFalse(tuberose.isUpdatingConnection)
        XCTAssertEqual(fixture.vpn.status, .disconnected)
        XCTAssertEqual(cancellations, 1)
        XCTAssertTrue(fixture.diagnostics.entries().isEmpty)
    }

    func testATunnelThatDoesNotStopIsReportedAndKeepsNothingElseFromBeingDone() async throws {
        let fixture = try TuberoseFixture(testCase: self)
        fixture.vpn.status = .connected
        let tuberose = fixture.makeTuberose(requestStop: { throw StopFailure() })
        recordOutcome(in: fixture)

        let result = await tuberose.withdrawCaptureConsentAndWait {}

        XCTAssertTrue(result.captureStopError is StopFailure)
        XCTAssertNil(result.diagnosticsError)
        XCTAssertFalse(tuberose.isConsentGranted)
        XCTAssertFalse(tuberose.isUpdatingConnection)
        XCTAssertTrue(fixture.diagnostics.entries().isEmpty)
    }

    func testWithNothingRunningNoStopFailureIsReported() async throws {
        let fixture = try TuberoseFixture(testCase: self)
        for status in [NEVPNStatus.disconnected, .invalid] {
            fixture.vpn.status = status
            let tuberose = fixture.makeTuberose(requestStop: { throw StopFailure() })

            let result = await tuberose.withdrawCaptureConsentAndWait {}

            XCTAssertTrue(result.isComplete, "\(status.rawValue)")
            XCTAssertFalse(tuberose.isConsentGranted)
        }
    }

    func testDiagnosticsThatCannotBeErasedAreReportedAfterConsentIsRevoked() async throws {
        let fixture = try TuberoseFixture(testCase: self)
        let tuberose = fixture.makeTuberose()
        try breakDiagnostics(of: fixture)

        let result = await tuberose.withdrawCaptureConsentAndWait {}

        XCTAssertNotNil(result.diagnosticsError)
        XCTAssertNil(result.captureStopError)
        XCTAssertFalse(result.isComplete)
        XCTAssertFalse(tuberose.isConsentGranted)
        XCTAssertEqual(tuberose.pendingWithdrawalError, result.errorMessage, "Kept until acknowledged")
    }

    func testWithdrawalLeavesTheFlagOfAStopThatIsAlreadyRunning() async throws {
        let fixture = try TuberoseFixture(testCase: self)
        let tuberose = fixture.makeTuberose()
        tuberose.isUpdatingConnection = true

        let result = await tuberose.withdrawCaptureConsentAndWait {}

        XCTAssertTrue(result.isComplete)
        XCTAssertTrue(tuberose.isUpdatingConnection)
    }

    func testATokenDeletionThatFailsAfterRecoveryCompletedIsKeptUntilAcknowledged() async throws {
        let failsToOpen = OSAllocatedUnfairLock(initialState: true)
        let fixture = try TuberoseFixture(testCase: self)
        let storage = HistoryStorage(open: { [container = fixture.container] in
            if failsToOpen.withLock({ $0 }) { throw OpenFailure() }
            return container
        })
        await storage.waitForOpen()
        let tuberose = fixture.makeTuberose(isStorageRecoveryActive: { storage.state != .ready })
        await tuberose.storedTokenLoad?.value
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        fixture.storage.deleteErrorHosts = Set(SSLProxyingListStore.defaultOptions.map(\.host))
        // Held until released, which each delete then passes on to the next one. Bounded, so that a failure cannot hang.
        fixture.storage.onDelete = { _ in
            _ = release.wait(timeout: .now() + 5)
            release.signal()
        }

        let deletion = Task { await tuberose.deleteStoredTokens() }
        let deadline = Date.now.addingTimeInterval(5)
        while !tuberose.isDeletingStoredTokens, Date.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(tuberose.isDeletingStoredTokens)
        let duplicate = await tuberose.deleteStoredTokens()
        XCTAssertFalse(duplicate)

        failsToOpen.withLock { $0 = false }
        storage.retry()
        await storage.waitForOpen()
        XCTAssertEqual(storage.state, .ready)
        XCTAssertTrue(tuberose.isDeletingStoredTokens, "Still in flight when the recovery screen goes away")
        XCTAssertNil(tuberose.nextPendingError, "The refused duplicate reports nothing")

        release.signal()
        let succeeded = await deletion.value

        XCTAssertFalse(succeeded)
        XCTAssertFalse(tuberose.isDeletingStoredTokens)
        let error = try XCTUnwrap(tuberose.nextPendingError)
        XCTAssertEqual(error.source, .tokenErasure)
        let expected = "\(DataErasureFailure.Part.tokens.title): \(MockTokenStorage.Failure.delete.localizedDescription)"
        XCTAssertEqual(error.message, expected)
        tuberose.acknowledgePendingError(id: error.id)
        XCTAssertNil(tuberose.nextPendingError)
    }

    func testATokenDeletionThatSucceedsRaisesNoFailure() async throws {
        let fixture = try TuberoseFixture(testCase: self)
        let host = "app.splatoon2.nintendo.net"
        fixture.storage.local[host] = try TokenFixture.token(host: host)
        let tuberose = await fixture.makeLoadedTuberose()

        let succeeded = await tuberose.deleteStoredTokens()

        XCTAssertTrue(succeeded)
        XCTAssertFalse(tuberose.isDeletingStoredTokens)
        XCTAssertNil(tuberose.nextPendingError)
        XCTAssertNil(fixture.storage.local[host])
        XCTAssertTrue(tuberose.tokens.isEmpty)
    }

    func testASingleTokenDeletionThatFailsLateIsKeptByTheClient() async throws {
        let host = "app.splatoon2.nintendo.net"
        let fixture = try TuberoseFixture(testCase: self)
        fixture.storage.local[host] = try TokenFixture.token(host: host)
        let tuberose = await fixture.makeLoadedTuberose()
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        fixture.storage.deleteErrorHosts = [host]
        fixture.storage.onDelete = { _ in
            _ = release.wait(timeout: .now() + 5)
            release.signal()
        }

        // As the screen does, which may be gone before this ends.
        let deletion = Task { await tuberose.deleteStoredToken(forHost: host) }
        let deadline = Date.now.addingTimeInterval(5)
        while !tuberose.deletingTokenHosts.contains(host), Date.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        let duplicate = await tuberose.deleteStoredToken(forHost: host)
        XCTAssertFalse(duplicate)
        XCTAssertNil(tuberose.nextPendingError, "Still in flight, and the refused duplicate reports nothing")

        release.signal()
        let succeeded = await deletion.value

        XCTAssertFalse(succeeded)
        XCTAssertTrue(tuberose.deletingTokenHosts.isEmpty)
        let error = try XCTUnwrap(tuberose.pendingTokenErasure)
        XCTAssertEqual(error.source, .tokenErasure)
        XCTAssertEqual(error.message, tokenFailureMessage(forHost: host))
        XCTAssertEqual(tuberose.tokens.map(\.host), [host])
    }

    private func tokenFailureMessage(forHost host: String) -> String {
        "\(DataErasureFailure.Part.tokens.title) (\(host)): \(MockTokenStorage.Failure.delete.localizedDescription)"
    }

    func testTokenDeletionsThatFailForTwoHostsAreBothKeptInOrder() async throws {
        let first = "app.splatoon2.nintendo.net", second = "app.smashbros.nintendo.net"
        let fixture = try TuberoseFixture(testCase: self)
        fixture.storage.local[first] = try TokenFixture.token(host: first)
        fixture.storage.local[second] = try TokenFixture.token(host: second)
        let tuberose = await fixture.makeLoadedTuberose()
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        fixture.storage.deleteErrorHosts = [first, second]
        // Both are in flight before either can fail. Bounded, so that a failure cannot hang.
        fixture.storage.onDelete = { _ in
            _ = release.wait(timeout: .now() + 5)
            release.signal()
        }
        var deletions: [Task<Bool, Never>] = []
        for host in [first, second] {
            deletions.append(Task { await tuberose.deleteStoredToken(forHost: host) })
            let deadline = Date.now.addingTimeInterval(5)
            while !tuberose.deletingTokenHosts.contains(host), Date.now < deadline {
                try await Task.sleep(for: .milliseconds(10))
            }
        }
        XCTAssertEqual(tuberose.deletingTokenHosts, [first, second])

        release.signal()
        for deletion in deletions {
            let succeeded = await deletion.value
            XCTAssertFalse(succeeded)
        }

        let expected = [tokenFailureMessage(forHost: first), tokenFailureMessage(forHost: second)]
        XCTAssertEqual(tuberose.pendingTokenErasures.map(\.message), expected)
        let shown = try XCTUnwrap(tuberose.nextPendingError)
        XCTAssertEqual(shown.message, expected[0])
        tuberose.acknowledgePendingError(id: shown.id)
        let following = try XCTUnwrap(tuberose.nextPendingError)
        XCTAssertEqual(following.message, expected[1])
        tuberose.acknowledgePendingError(id: following.id)
        XCTAssertNil(tuberose.nextPendingError)
    }

    func testRecoveryStringsExistInBothLanguages() throws {
        let keys = [
            "Delete Plugin Diagnostics", "Delete Plugin Diagnostics?", "DELETE_PLUGIN_DIAGNOSTICS_CONFIRMATION",
            "Plugin Diagnostics Deleted", "Consent Withdrawn",
        ]
        for language in ["en", "ja"] {
            let path = try XCTUnwrap(Bundle.main.path(forResource: language, ofType: "lproj"))
            let bundle = try XCTUnwrap(Bundle(path: path))
            for key in keys {
                XCTAssertNotEqual(bundle.localizedString(forKey: key, value: "missing", table: nil), "missing", "\(language) \(key)")
            }
        }
    }
}
