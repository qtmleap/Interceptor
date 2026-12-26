//
//  CaptureStateTests.swift
//  InterceptorTests
//
//  One VPN state for every start and stop control.
//

@testable import Interceptor
import Mudmouth
import NetworkExtension
import XCTest

@MainActor
private final class StopProbe {
    weak var tuberose: Tuberose?
    var wasPending = false
}

@MainActor
final class CaptureStateTests: XCTestCase {
    private struct Dropped: LocalizedError {
        var errorDescription: String? { "The tunnel dropped" }
    }

    func testControlsWaitOutTransitions() async throws {
        let fixture = try TuberoseFixture(testCase: self)
        let tuberose = fixture.makeTuberose()
        for status in [NEVPNStatus.connecting, .disconnecting, .reasserting] {
            fixture.vpn.status = status
            XCTAssertTrue(tuberose.isCaptureControlDisabled, "\(status.rawValue)")
            try await tuberose.updateCapture(enabled: true)
            try await tuberose.updateCapture(enabled: false)
            await assertThrowsErrorAsync { try await tuberose.startCapture() }
        }
        XCTAssertEqual(fixture.vpn.connects, 0)
        XCTAssertEqual(fixture.vpn.disconnects, 0)
        for status in [NEVPNStatus.connected, .disconnected, .invalid] {
            fixture.vpn.status = status
            XCTAssertFalse(tuberose.isCaptureControlDisabled, "\(status.rawValue)")
        }
    }

    func testAutoConnectSkipsARunningTunnel() async throws {
        let fixture = try TuberoseFixture(testCase: self)
        let tuberose = fixture.makeTuberose()
        tuberose.activateOnForeground = true
        for status in [NEVPNStatus.connected, .connecting, .reasserting, .disconnecting] {
            fixture.vpn.status = status
            await tuberose.autoConnect()
        }
        XCTAssertEqual(fixture.vpn.connects, 0)

        fixture.vpn.status = .disconnected
        await tuberose.autoConnect()
        XCTAssertEqual(fixture.vpn.connects, 1)
    }

    func testRestartStopsBeforeStartingAgain() async throws {
        let fixture = try TuberoseFixture(testCase: self)
        let tuberose = fixture.makeTuberose()
        fixture.vpn.status = .connected
        fixture.vpn.pending = [.disconnecting, .disconnected]

        await tuberose.restartCapture()

        XCTAssertEqual(fixture.vpn.disconnects, 1)
        XCTAssertEqual(fixture.vpn.connects, 1)
        XCTAssertNil(tuberose.lastConnectionError)
    }

    func testRestartReportsATunnelThatDoesNotStop() async throws {
        let fixture = try TuberoseFixture(testCase: self)
        let tuberose = fixture.makeTuberose()
        fixture.vpn.status = .connected

        await tuberose.restartCapture()

        XCTAssertEqual(fixture.vpn.connects, 0)
        XCTAssertNotNil(tuberose.lastConnectionError)
    }

    func testOnlyUnexpectedDisconnectsAreReported() async throws {
        let fixture = try TuberoseFixture(testCase: self)
        let tuberose = fixture.makeTuberose()
        fixture.vpn.disconnectError = Dropped()

        fixture.vpn.status = .connected
        await tuberose.vpnStatusDidChange()
        fixture.vpn.status = .disconnecting
        await tuberose.vpnStatusDidChange()
        fixture.vpn.status = .disconnected
        await tuberose.vpnStatusDidChange()
        XCTAssertEqual(tuberose.lastDisconnectError, "The tunnel dropped")

        tuberose.lastDisconnectError = nil
        fixture.vpn.status = .connected
        await tuberose.vpnStatusDidChange()
        tuberose.stopVPNTunnel()
        fixture.vpn.status = .disconnected
        await tuberose.vpnStatusDidChange()
        XCTAssertNil(tuberose.lastDisconnectError, "Stopping here is expected")
    }

    func testStopStaysPendingUntilTheTunnelIsDown() async throws {
        let fixture = try TuberoseFixture(testCase: self)
        let probe = StopProbe()
        let tuberose = fixture.makeTuberose(requestStop: { probe.wasPending = probe.tuberose?.isCaptureControlDisabled == true })
        probe.tuberose = tuberose
        fixture.vpn.status = .connected
        fixture.vpn.pending = [.connected, .disconnecting, .disconnected]

        try await tuberose.updateCapture(enabled: false)

        XCTAssertTrue(probe.wasPending)
        XCTAssertEqual(fixture.vpn.reads, 3)
        XCTAssertFalse(tuberose.isUpdatingConnection)
        XCTAssertNil(tuberose.lastConnectionError)
    }

    func testAStopThatThrowsIsReported() async throws {
        let fixture = try TuberoseFixture(testCase: self)
        let tuberose = fixture.makeTuberose(requestStop: { throw Dropped() })
        fixture.vpn.status = .connected

        await assertThrowsErrorAsync { try await tuberose.updateCapture(enabled: false) }

        XCTAssertEqual(tuberose.lastConnectionError, "The tunnel dropped")
        XCTAssertEqual(tuberose.connectionErrorKind, .stop)
        XCTAssertFalse(tuberose.isUpdatingConnection)
        XCTAssertTrue(tuberose.isExpectingCapture, "Still running, so a later drop is news")
    }

    func testATunnelThatStaysUpAfterStopIsReported() async throws {
        let fixture = try TuberoseFixture(testCase: self)
        let tuberose = fixture.makeTuberose()
        fixture.vpn.status = .connected

        await tuberose.setCapture(enabled: false)

        XCTAssertNotNil(tuberose.lastConnectionError)
        XCTAssertEqual(tuberose.connectionErrorKind, .stop)
    }

    func testTheRecoveryStopAlsoWorksWhileConnecting() async throws {
        let fixture = try TuberoseFixture(testCase: self)
        let tuberose = fixture.makeTuberose()
        fixture.vpn.status = .connecting
        fixture.vpn.pending = [.disconnected]

        await tuberose.stopCaptureDuringRecovery()

        XCTAssertEqual(fixture.vpn.disconnects, 1)
        XCTAssertNil(tuberose.lastConnectionError)
    }

    func testOnlyAMissingSetupOffersTheSetupFlow() async throws {
        let fixture = try TuberoseFixture(testCase: self)
        let tuberose = fixture.makeTuberose()
        tuberose.activateOnForeground = true

        await tuberose.autoConnect { throw MudmouthError.certificateNotTrusted }
        XCTAssertEqual(tuberose.connectionErrorKind, .startNeedsSetup)

        await tuberose.autoConnect { throw NSError(domain: "Mudmouth", code: 1) }
        XCTAssertEqual(tuberose.connectionErrorKind, .startNeedsSetup)

        await tuberose.autoConnect { throw Dropped() }
        XCTAssertEqual(tuberose.connectionErrorKind, .start)
    }

    func testRecentFailuresAreNarrowedToTheHostNewestFirst() {
        let old = CaptureFailure(host: "A.example.com", reason: "aborted", date: Date(timeIntervalSince1970: 1))
        let new = CaptureFailure(host: "a.example.com", reason: "upstream_502", date: Date(timeIntervalSince1970: 2))
        let other = CaptureFailure(host: "b.example.com", reason: "aborted")

        XCTAssertEqual(RecentFailuresSection.failures([old, other, new], host: "a.example.com"), [new, old])
    }
}
