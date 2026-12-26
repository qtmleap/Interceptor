//
//  StorageRecoveryActionsTests.swift
//  InterceptorTests
//
//  What stays possible while the history store cannot be opened.
//

@testable import Interceptor
@testable import Mudmouth
import NetworkExtension
import SwiftData
import XCTest

@MainActor
final class StorageRecoveryActionsTests: XCTestCase {
    private struct StopFailure: Error {}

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
