//
//  AutoConnectSuppressionTests.swift
//  InterceptorTests
//
//  A capture the user stopped stays stopped until they start it or leave the app.
//

@testable import Interceptor
@testable import Mudmouth
import NetworkExtension
import UIKit
import XCTest

@MainActor
final class AutoConnectSuppressionTests: XCTestCase {
    /// Lets the task started by an activation run, to see that it connects nothing.
    private func settle() async throws {
        try await Task.sleep(for: .milliseconds(100))
    }

    /// Waits for the task started by an activation to connect.
    private func waitForConnects(_ count: Int, of vpn: FakeVPN) async throws {
        let deadline = Date.now.addingTimeInterval(5)
        while vpn.connects < count, Date.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(vpn.connects, count)
    }

    private func makeTuberose(_ fixture: TuberoseFixture, connect: VPNStart? = nil) -> Tuberose {
        let tuberose = fixture.makeTuberose(requestStop: { fixture.vpn.status = .disconnected }, connect: connect)
        tuberose.activateOnForeground = true
        return tuberose
    }

    func testAManualStopOutlastsAnInterruptionButNotATripToTheBackground() async throws {
        let fixture = try TuberoseFixture(testCase: self)
        // A center of its own, as the app that hosts the tests listens to the shared one.
        let notifications = NotificationCenter()
        let tuberose = fixture.makeTuberose(
            observeLifecycle: true, requestStop: { fixture.vpn.status = .disconnected }, notifications: notifications,
        )
        tuberose.activateOnForeground = true
        let post = { (name: Notification.Name) in notifications.post(name: name, object: nil) }
        post(UIApplication.didBecomeActiveNotification)
        try await waitForConnects(1, of: fixture.vpn)
        // The control is busy until the automatic start has ended.
        while tuberose.isUpdatingConnection {
            await Task.yield()
        }

        try await tuberose.updateCapture(enabled: false)
        // As when Control Center or a system alert covers the app.
        post(UIApplication.willResignActiveNotification)
        post(UIApplication.didBecomeActiveNotification)
        try await settle()
        XCTAssertEqual(fixture.vpn.connects, 1)
        XCTAssertTrue(tuberose.isAutoConnectSuppressedByManualStop)

        post(UIApplication.willResignActiveNotification)
        post(UIApplication.didEnterBackgroundNotification)
        post(UIApplication.didBecomeActiveNotification)
        try await waitForConnects(2, of: fixture.vpn)
    }

    func testEveryControlThatStopsSuppressesAndEveryStartLiftsIt() async throws {
        let fixture = try TuberoseFixture(testCase: self)
        let tuberose = makeTuberose(fixture)
        let stops: [() async -> Void] = [
            { await tuberose.setCapture(enabled: false) },
            { await tuberose.stopCaptureDuringRecovery() },
        ]
        let starts: [() async -> Void] = [
            { await tuberose.setCapture(enabled: true) },
            { await tuberose.restartCapture() },
        ]
        for stop in stops {
            for start in starts {
                await stop()
                XCTAssertTrue(tuberose.isAutoConnectSuppressedByManualStop)
                let connects = fixture.vpn.connects
                await tuberose.autoConnect()
                XCTAssertEqual(fixture.vpn.connects, connects)

                await start()
                XCTAssertFalse(tuberose.isAutoConnectSuppressedByManualStop)
                XCTAssertEqual(fixture.vpn.connects, connects + 1)
            }
        }
    }

    /// Restart, withdrawal and recovery stop the tunnel themselves, which is not the user turning capture off.
    func testAStopTheUserDidNotAskForDoesNotSuppress() async throws {
        let fixture = try TuberoseFixture(testCase: self)
        let tuberose = makeTuberose(fixture)

        tuberose.stopVPNTunnel()
        try await tuberose.stopVPNTunnelAndWait()

        XCTAssertFalse(tuberose.isAutoConnectSuppressedByManualStop)
        await tuberose.autoConnect()
        XCTAssertEqual(fixture.vpn.connects, 1)
    }

    func testRevokingConsentLiftsTheSuppression() async throws {
        let fixture = try TuberoseFixture(testCase: self)
        let tuberose = makeTuberose(fixture)
        await tuberose.setCapture(enabled: false)

        tuberose.revokeCaptureConsent()

        XCTAssertFalse(tuberose.isAutoConnectSuppressedByManualStop)
    }

    func testASuppressionSetWhileAnAutomaticStartWaitsCallsItOff() async throws {
        let fixture = try TuberoseFixture(testCase: self)
        let gate = MainActorGate()
        var answers: [Bool] = []
        let tuberose = makeTuberose(fixture, connect: { shouldStart in
            await gate.wait()
            answers.append(shouldStart?() ?? true)
        })
        let connecting = Task { await tuberose.autoConnect() }
        await gate.entered()

        tuberose.setAutoConnectSuppressed(true)
        gate.open()
        await connecting.value

        XCTAssertEqual(answers, [false])
    }
}
