//
//  ConsentAndErasureStateTests.swift
//  InterceptorTests
//
//  Withdrawal and deletion outlive the screens that start them.
//

@testable import Interceptor
@testable import Mudmouth
import XCTest

@MainActor
final class ConsentAndErasureStateTests: XCTestCase {
    private struct ClearFailure: LocalizedError {
        var errorDescription: String? { "The failure log is locked" }
    }

    private func assertUnconfirmed(_ result: ConsentWithdrawalResult, _ tuberose: Tuberose) {
        XCTAssertEqual(result.captureStopError as? CaptureControlError, .stopUnconfirmed)
        XCTAssertFalse(result.isComplete)
        XCTAssertFalse(tuberose.isConsentGranted, "Consent is revoked even when the stop is unconfirmed")
        XCTAssertFalse(tuberose.isWithdrawingConsent)
        XCTAssertFalse(tuberose.isUpdatingConnection)
        XCTAssertEqual(tuberose.pendingWithdrawalError, result.errorMessage)
        XCTAssertTrue(result.errorMessage?.contains(String(localized: "CONSENT_WITHDRAW_STOP_UNCONFIRMED")) == true)
    }

    /// The recovery screen's path: the history store is closed and the status cannot be read.
    func testAnUnavailableStatusIsNotAConfirmedStopDuringRecovery() async throws {
        let fixture = try TuberoseFixture(testCase: self)
        fixture.vpn.isUnavailable = true
        var requests = 0
        let tuberose = fixture.makeTuberose(requestStop: { requests += 1 }, isStorageRecoveryActive: { true })
        var cancellations = 0

        let result = await tuberose.withdrawCaptureConsentAndWait { cancellations += 1 }

        assertUnconfirmed(result, tuberose)
        XCTAssertEqual(requests, 1)
        XCTAssertEqual(cancellations, 1)
    }

    /// The consent screen's path: Agree stays blocked while stopping, and the failure outlives that screen.
    func testAnUnavailableStatusKeepsAgreeBlockedAndIsReportedUntilAcknowledged() async throws {
        let fixture = try TuberoseFixture(testCase: self)
        fixture.vpn.status = .connected
        fixture.vpn.isUnavailable = true
        var tuberose: Tuberose!
        var wasBlocked = false
        tuberose = fixture.makeTuberose(requestStop: { wasBlocked = tuberose.isConsentGrantBlocked })

        let result = await tuberose.withdrawCaptureConsentAndWait {}

        assertUnconfirmed(result, tuberose)
        XCTAssertTrue(wasBlocked)
        XCTAssertFalse(tuberose.isConsentGrantBlocked)

        try tuberose.acknowledgePendingError(id: XCTUnwrap(tuberose.nextPendingError).id)
        XCTAssertNil(tuberose.pendingWithdrawalError)
    }

    func testAStatusThatBecomesReadableConfirmsTheStop() async throws {
        let fixture = try TuberoseFixture(testCase: self)
        fixture.vpn.isUnavailable = true
        let tuberose = fixture.makeTuberose(requestStop: { fixture.vpn.isUnavailable = false })

        let result = await tuberose.withdrawCaptureConsentAndWait {}

        XCTAssertTrue(result.isComplete)
        XCTAssertNil(tuberose.pendingWithdrawalError)
    }

    func testAnUnavailableStatusFailsTheOrdinaryStopToo() async throws {
        let fixture = try TuberoseFixture(testCase: self)
        fixture.vpn.isUnavailable = true
        let tuberose = fixture.makeTuberose()

        await assertThrowsErrorAsync { try await tuberose.stopVPNTunnelAndWait() } verify: {
            XCTAssertEqual($0 as? CaptureControlError, .stopUnconfirmed)
        }
    }

    func testASecondWithdrawalJoinsTheOneRunning() async throws {
        let fixture = try TuberoseFixture(testCase: self)
        fixture.vpn.status = .connected
        var requests = 0
        let tuberose = fixture.makeTuberose(requestStop: {
            requests += 1
            try await Task.sleep(for: .milliseconds(100))
            fixture.vpn.status = .disconnected
        })

        async let first = tuberose.withdrawCaptureConsentAndWait {}
        async let second = tuberose.withdrawCaptureConsentAndWait {}
        let results = await [first, second]

        XCTAssertTrue(results.allSatisfy(\.isComplete))
        XCTAssertEqual(requests, 1)
    }

    func testADelayedFailingDeletionRefusesAnotherAndKeepsItsError() async throws {
        let fixture = try TuberoseFixture(testCase: self)
        try fixture.insertSplatoon2Record(session: "one")
        fixture.failures.clearError = ClearFailure()
        let tuberose = fixture.makeTuberose()
        // Holds the deletion at the lock it shares with the tunnel.
        let lockURL = fixture.lockURL
        let isHeld = expectation(description: "lock held")
        let release = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
            try? SharedStoreLock.withLock(lockURL: lockURL) {
                isHeld.fulfill()
                release.wait()
            }
        }
        await fulfillment(of: [isHeld], timeout: 5)
        defer { release.signal() }

        let first = Task { await tuberose.deleteSavedData(in: fixture.context) }
        let deadline = Date.now.addingTimeInterval(5)
        while !tuberose.isDeletingSavedData, Date.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(tuberose.isDeletingSavedData)
        XCTAssertTrue(tuberose.isConsentGrantBlocked)

        // Cleared away from the main actor, so not necessarily yet.
        while fixture.failures.clears == 0, Date.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }

        let second = await tuberose.deleteSavedData(in: fixture.context)

        XCTAssertFalse(second)
        XCTAssertEqual(fixture.failures.clears, 1, "The second request deletes nothing")
        XCTAssertNil(tuberose.pendingDataErasureError)

        release.signal()
        let succeeded = await first.value

        XCTAssertFalse(succeeded)
        XCTAssertFalse(tuberose.isDeletingSavedData)
        XCTAssertTrue(tuberose.pendingDataErasureError?.contains("The failure log is locked") == true)
        try tuberose.acknowledgePendingError(id: XCTUnwrap(tuberose.pendingDataErasure).id)
        XCTAssertNil(tuberose.pendingDataErasureError)
    }

    func testEachFailureNeedsItsOwnAcknowledgement() throws {
        let tuberose = try TuberoseFixture(testCase: self).makeTuberose()
        tuberose.pendingDataErasureError = "deletion"
        tuberose.pendingWithdrawalError = "withdrawal"

        try tuberose.acknowledgePendingError(id: XCTUnwrap(tuberose.nextPendingError).id)

        XCTAssertNil(tuberose.pendingWithdrawalError)
        XCTAssertEqual(tuberose.pendingDataErasureError, "deletion")
        try tuberose.acknowledgePendingError(id: XCTUnwrap(tuberose.nextPendingError).id)
        XCTAssertNil(tuberose.nextPendingError)
    }

    func testTheNewStringsExistInBothLanguages() throws {
        let keys = ["CAPTURE_STOP_UNCONFIRMED", "CONSENT_WITHDRAW_STOP_UNCONFIRMED"]
        for language in ["en", "ja"] {
            let path = try XCTUnwrap(Bundle.main.path(forResource: language, ofType: "lproj"))
            let bundle = try XCTUnwrap(Bundle(path: path))
            for key in keys {
                XCTAssertNotEqual(bundle.localizedString(forKey: key, value: "missing", table: nil), "missing", "\(language) \(key)")
            }
        }
    }
}

/// A start waits for the VPN configuration, and a restart first for the stop. Consent withdrawn and granted again
/// meanwhile does not revive the request.
extension ConsentAndErasureStateTests {
    private enum Wait { case stop, start }

    /// Holds `request` at `wait`, withdraws and grants consent there when `isWithdrawn`, and checks whether the tunnel
    /// is started.
    private func perform(
        _ request: @escaping @MainActor (Tuberose) async -> Void,
        heldAt wait: Wait,
        isWithdrawn: Bool,
    ) async throws {
        let fixture = try TuberoseFixture(testCase: self)
        let gate = MainActorGate()
        var answers: [Bool] = []
        let tuberose = fixture.makeTuberose(
            requestStop: {
                if wait == .stop { await gate.wait() }
                fixture.vpn.status = .disconnected
            },
            connect: { shouldStart in
                if wait == .start { await gate.wait() }
                // A start that was given no check counts as allowed.
                answers.append(shouldStart?() ?? true)
                if answers.last == true { fixture.vpn.connect() }
            },
        )
        let running = Task { await request(tuberose) }
        await gate.entered()
        if isWithdrawn {
            tuberose.revokeCaptureConsent()
            CaptureAuthorization.grant(in: fixture.consentStore)
        }
        gate.open()
        await running.value

        XCTAssertEqual(answers, [!isWithdrawn])
        XCTAssertEqual(fixture.vpn.connects, isWithdrawn ? 0 : 1)
        XCTAssertEqual(tuberose.isExpectingCapture, !isWithdrawn)
        XCTAssertNil(tuberose.lastConnectionError)
        XCTAssertFalse(tuberose.isUpdatingConnection)
    }

    private func manualStart(isWithdrawn: Bool) async throws {
        let request: @MainActor (Tuberose) async -> Void = { tuberose in
            do {
                try await tuberose.startVPNTunnel()
                XCTAssertFalse(isWithdrawn, "A start that was called off says so")
            } catch {
                XCTAssertTrue(isWithdrawn && error is CancellationError, "\(error)")
            }
        }
        try await perform(request, heldAt: .start, isWithdrawn: isWithdrawn)
    }

    func testAManualStartGoesAheadWhileConsentStands() async throws {
        try await manualStart(isWithdrawn: false)
    }

    func testAManualStartIsCalledOffForAConsentWithdrawnAndGrantedAgainDuringIt() async throws {
        try await manualStart(isWithdrawn: true)
    }

    func testARestartGoesAheadWhileConsentStands() async throws {
        for wait in [Wait.stop, .start] {
            try await perform({ await $0.restartCapture() }, heldAt: wait, isWithdrawn: false)
        }
    }

    func testARestartIsCalledOffForAConsentWithdrawnAndGrantedAgainDuringTheStop() async throws {
        try await perform({ await $0.restartCapture() }, heldAt: .stop, isWithdrawn: true)
    }

    func testARestartIsCalledOffForAConsentWithdrawnAndGrantedAgainDuringTheStart() async throws {
        try await perform({ await $0.restartCapture() }, heldAt: .start, isWithdrawn: true)
    }
}
