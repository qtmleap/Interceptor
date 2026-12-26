//
//  AutoConnectForegroundTests.swift
//  InterceptorTests
//
//  An automatic start does not outlive the visit to the app that asked for it.
//

@testable import Interceptor
import NetworkExtension
import UIKit
import XCTest

@MainActor
final class AutoConnectForegroundTests: XCTestCase {
    /// A center of its own, as the app that hosts the tests listens to the shared one.
    private let notifications = NotificationCenter()

    private func post(_ name: Notification.Name) {
        notifications.post(name: name, object: nil)
    }

    /// The start stops right before it would authorize the tunnel, until `gate` is opened. Only the first one.
    private func makeTuberose(_ fixture: TuberoseFixture, gate: MainActorGate, answers: Answers) -> Tuberose {
        let tuberose = fixture.makeTuberose(
            observeLifecycle: true,
            connect: { shouldStart in
                answers.starts += 1
                if answers.starts == 1 { await gate.wait() }
                let isAllowed = shouldStart?() ?? true
                answers.all.append(isAllowed)
                if isAllowed { fixture.vpn.connect() }
            },
            notifications: notifications,
        )
        tuberose.activateOnForeground = true
        return tuberose
    }

    @MainActor
    private final class Answers {
        var starts = 0
        var all: [Bool] = []
    }

    func testAStartSuspendedAcrossATripToTheBackgroundIsCalledOff() async throws {
        for isDirect in [true, false] {
            let fixture = try TuberoseFixture(testCase: self)
            let gate = MainActorGate()
            let answers = Answers()
            let tuberose = makeTuberose(fixture, gate: gate, answers: answers)
            var direct: Task<Void, Never>?
            if isDirect {
                direct = Task { await tuberose.autoConnect() }
            } else {
                post(UIApplication.didBecomeActiveNotification)
            }
            await gate.entered()
            let automatic = tuberose.autoConnectTask

            post(UIApplication.didEnterBackgroundNotification)
            gate.open()
            await direct?.value
            await automatic?.value

            XCTAssertEqual(answers.all, [false], "\(isDirect)")
            XCTAssertEqual(fixture.vpn.connects, 0, "\(isDirect)")
            XCTAssertNil(tuberose.lastConnectionError)
        }
    }

    func testAStartStillReadingTheStatusInTheBackgroundIsNeverMade() async throws {
        let fixture = try TuberoseFixture(testCase: self)
        let gate = MainActorGate()
        var source = fixture.vpn.source
        source.current = {
            await gate.wait()
            return .disconnected
        }
        let tuberose = fixture.makeTuberose(observeLifecycle: true, vpnSource: source, notifications: notifications)
        tuberose.activateOnForeground = true
        post(UIApplication.didBecomeActiveNotification)
        await gate.entered()

        post(UIApplication.didEnterBackgroundNotification)
        gate.open()
        await tuberose.autoConnectTask?.value

        XCTAssertEqual(fixture.vpn.connects, 0)
        XCTAssertFalse(tuberose.isUpdatingConnection)
    }

    func testComingBackWhileTheOldStartIsStillEndingConnectsOnce() async throws {
        let fixture = try TuberoseFixture(testCase: self)
        let gate = MainActorGate()
        let answers = Answers()
        let tuberose = makeTuberose(fixture, gate: gate, answers: answers)
        post(UIApplication.didBecomeActiveNotification)
        await gate.entered()

        post(UIApplication.didEnterBackgroundNotification)
        post(UIApplication.didBecomeActiveNotification)
        let latest = tuberose.autoConnectTask
        gate.open()
        await latest?.value

        XCTAssertEqual(answers.all, [false, true])
        XCTAssertEqual(fixture.vpn.connects, 1)
    }
}
