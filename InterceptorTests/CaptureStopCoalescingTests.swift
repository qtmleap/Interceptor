//
//  CaptureStopCoalescingTests.swift
//  InterceptorTests
//
//  One stop at a time, and none that outlives a withdrawal or reaches a session started after it.
//

@testable import Interceptor
@testable import Mudmouth
import NetworkExtension
import XCTest

@MainActor
final class CaptureStopCoalescingTests: XCTestCase {
    private struct StopFailure: Error {}

    /// A tunnel whose stop is held at `gate`, and what happened to it in order.
    @MainActor
    private final class Tunnel {
        let gate = MainActorGate()
        var events: [String] = []
        var failsToStop = false
    }

    private let tunnel = Tunnel()

    private func makeTuberose(_ fixture: TuberoseFixture) -> Tuberose {
        fixture.makeTuberose(
            requestStop: { [tunnel] in
                tunnel.events.append("stop requested")
                await tunnel.gate.wait()
                tunnel.events.append("stop finished")
                if tunnel.failsToStop { throw StopFailure() }
                fixture.vpn.status = .disconnected
            },
            connect: { [tunnel] shouldStart in
                guard shouldStart?() != false else { return }
                tunnel.events.append("start")
                fixture.vpn.connect()
            },
        )
    }

    private func settle() async {
        for _ in 0 ..< 100 {
            await Task.yield()
        }
    }

    func testADelayedStopEndsBeforeTheNextStartAndCannotStopIt() async throws {
        for failsToStop in [false, true] {
            let fixture = try TuberoseFixture(testCase: self)
            let tuberose = makeTuberose(fixture)
            tunnel.events = []
            // Whether or not the stop succeeds, its error is not the start's.
            tunnel.failsToStop = failsToStop
            fixture.vpn.status = .connected

            tuberose.stopVPNTunnel()
            await tunnel.gate.entered()
            tuberose.revokeCaptureConsent()
            CaptureAuthorization.grant(in: fixture.consentStore)
            let starting = Task { try await tuberose.startVPNTunnel() }
            await settle()
            XCTAssertEqual(tunnel.events, ["stop requested"], "The start waits, and the second stop joined the first")

            tunnel.gate.open()
            try await starting.value
            await settle()

            XCTAssertEqual(tunnel.events, ["stop requested", "stop finished", "start"])
            XCTAssertEqual(fixture.vpn.status, .connected)
            XCTAssertTrue(tuberose.isExpectingCapture)
        }
    }

    func testConsentWithdrawnWhileAStartWaitsForAStopCallsItOff() async throws {
        let fixture = try TuberoseFixture(testCase: self)
        let tuberose = makeTuberose(fixture)
        tuberose.stopVPNTunnel()
        await tunnel.gate.entered()
        let starting = Task { try await tuberose.startVPNTunnel() }
        await settle()

        tuberose.revokeCaptureConsent()
        tunnel.gate.open()

        await assertThrowsErrorAsync { try await starting.value } verify: {
            XCTAssertTrue($0 is CancellationError, "\($0)")
        }
        XCTAssertEqual(fixture.vpn.connects, 0)
    }

    func testAWithdrawalWaitsForAStopStillRunningThoughTheTunnelReadsAsDown() async throws {
        for failsToStop in [false, true] {
            let fixture = try TuberoseFixture(testCase: self)
            let tuberose = makeTuberose(fixture)
            tunnel.failsToStop = failsToStop
            tuberose.stopVPNTunnel()
            await tunnel.gate.entered()
            var isFinished = false
            let withdrawal = Task {
                defer { isFinished = true }
                return await tuberose.withdrawCaptureConsentAndWait {}
            }
            await settle()
            XCTAssertTrue(fixture.vpn.status.isStopped)
            XCTAssertFalse(isFinished)
            XCTAssertTrue(tuberose.isConsentGrantBlocked)

            tunnel.gate.open()
            let result = await withdrawal.value

            XCTAssertTrue(result.isComplete, "A tunnel that is down needs no report")
            XCTAssertNil(tuberose.activeStop)
        }
    }

    func testAutoConnectWaitsForAStopInsteadOfGivingUp() async throws {
        let fixture = try TuberoseFixture(testCase: self)
        let tuberose = makeTuberose(fixture)
        tuberose.activateOnForeground = true
        fixture.vpn.status = .connected
        tuberose.stopVPNTunnel()
        await tunnel.gate.entered()
        let connecting = Task { await tuberose.autoConnect() }
        await settle()
        XCTAssertEqual(tunnel.events, ["stop requested"])

        tunnel.gate.open()
        await connecting.value

        XCTAssertEqual(tunnel.events, ["stop requested", "stop finished", "start"])
    }
}
