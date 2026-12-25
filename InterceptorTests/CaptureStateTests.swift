//
//  CaptureStateTests.swift
//  InterceptorTests
//
//  One VPN state for every start and stop control.
//

@testable import Interceptor
import NetworkExtension
import XCTest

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
}
