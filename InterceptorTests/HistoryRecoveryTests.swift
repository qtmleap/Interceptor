//
//  HistoryRecoveryTests.swift
//  InterceptorTests
//
//  Serialized recovery of an unopenable history store.
//

@testable import Interceptor
@testable import Mudmouth
import NetworkExtension
import SwiftData
import XCTest

@MainActor
final class HistoryRecoveryTests: XCTestCase {
    private struct OpenFailure: Error {}

    private final class Store {
        var failsToOpen = true
        var resets = 0
        var stops = 0
        var onOpen: () -> Void = {}
        var onReset: () -> Void = {}
    }

    private let store = Store()
    private let vpn = FakeVPN()
    /// The status cannot be read for as long as this is set.
    private var isStatusUnavailable = false

    private func makeStorage(reset: (@MainActor () throws -> Void)? = nil) -> HistoryStorage {
        HistoryStorage(
            open: { [store] in
                store.onOpen()
                if store.failsToOpen { throw OpenFailure() }
                let configuration = ModelConfiguration(isStoredInMemoryOnly: true, groupContainer: .none, cloudKitDatabase: .none)
                return try ModelContainer(for: RecordGroup.self, Record.self, configurations: configuration)
            },
            reset: reset ?? { [store] in
                store.onReset()
                store.resets += 1
                store.failsToOpen = false
            },
            stopCapture: { [store] in store.stops += 1 },
            checkVPNStatus: { [self] in
                isStatusUnavailable ? .unavailable : await .status(vpn.source.current())
            },
            waiter: vpn.waiter,
        )
    }

    func testResetRefusesWhileTheTunnelIsActive() async {
        let storage = makeStorage()
        for status in [NEVPNStatus.connected, .connecting, .disconnecting, .reasserting] {
            vpn.status = status
            let result = await storage.reset()
            XCTAssertEqual(result, .captureStillActive, "\(status.rawValue)")
            XCTAssertEqual(storage.state, .failed)
            XCTAssertNil(storage.container)
        }
        XCTAssertEqual(store.resets, 0, "Nothing is deleted while the tunnel may be writing")
    }

    func testAnUnreadableStatusRefusesTheResetUntilItCanBeRead() async {
        let storage = makeStorage()
        isStatusUnavailable = true

        let refused = await storage.reset()

        XCTAssertEqual(refused, .captureStillActive)
        XCTAssertEqual(storage.state, .failed)
        XCTAssertEqual(store.resets, 0)

        isStatusUnavailable = false
        vpn.status = .disconnected
        let result = await storage.reset()

        XCTAssertEqual(result, .completed)
        XCTAssertEqual(store.resets, 1)
    }

    func testResetWaitsForTheTunnelToStopThenPublishesAFreshStore() async {
        let storage = makeStorage()
        vpn.pending = [.connected, .disconnecting, .disconnected]
        var containerDuringReset: ModelContainer?
        store.onReset = { containerDuringReset = storage.container }

        let result = await storage.reset()

        XCTAssertEqual(result, .completed)
        XCTAssertEqual(storage.state, .ready)
        XCTAssertNotNil(storage.container)
        XCTAssertNil(containerDuringReset)
        XCTAssertNil(storage.failure)
        XCTAssertEqual(store.stops, 1)
        XCTAssertEqual(store.resets, 1)
        XCTAssertEqual(vpn.reads, 3)
    }

    func testResetProceedsWithoutAVPNConfiguration() async {
        vpn.status = .invalid
        let result = await makeStorage().reset()
        XCTAssertEqual(result, .completed)
    }

    func testRetryAndASecondResetAreRefusedWhileResetting() async {
        let gate = Gate()
        let slow = HistoryStorage(
            open: { throw OpenFailure() },
            reset: {},
            stopCapture: {},
            checkVPNStatus: {
                await gate.wait()
                return .status(.disconnected)
            },
        )
        let running = Task { await slow.reset() }
        await gate.entered()

        XCTAssertEqual(slow.state, .resetting)
        XCTAssertFalse(slow.canRetry)
        XCTAssertFalse(slow.canReset)
        slow.retry()
        XCTAssertEqual(slow.state, .resetting, "Retry does nothing during a reset")
        let second = await slow.reset()
        XCTAssertEqual(second, .refused)

        gate.open()
        _ = await running.value
        XCTAssertEqual(slow.state, .failed)
        XCTAssertTrue(slow.canRetry)
    }

    func testResetIsUnavailableWhileRetryingAndOnceOpen() async {
        let storage = makeStorage()
        var observed: [Bool] = []
        store.onOpen = { observed = [storage.canReset, storage.canRetry, storage.state == .retrying] }
        store.failsToOpen = false

        storage.retry()

        XCTAssertEqual(observed, [false, false, true])
        XCTAssertEqual(storage.state, .ready)
        let result = await storage.reset()
        XCTAssertEqual(result, .refused, "An open store is never erased here")
        XCTAssertEqual(store.resets, 0)
    }

    func testAutoConnectSkipsWhileStorageRecoveryIsActive() async throws {
        let storage = makeStorage()
        let fixture = try TuberoseFixture(testCase: self)
        let tuberose = fixture.makeTuberose(isStorageRecoveryActive: { storage.state != .ready })
        tuberose.activateOnForeground = true

        await tuberose.autoConnect()
        XCTAssertEqual(storage.state, .failed)
        XCTAssertEqual(fixture.vpn.connects, 0)

        store.failsToOpen = false
        storage.retry()
        await tuberose.autoConnect()
        XCTAssertEqual(fixture.vpn.connects, 1)
    }

    /// Recovery can begin while the status is still being read.
    func testAutoConnectChecksForRecoveryAgainAfterReadingTheStatus() async throws {
        let fixture = try TuberoseFixture(testCase: self)
        let tuberose = fixture.makeTuberose(isStorageRecoveryActive: { fixture.vpn.reads > 0 })
        tuberose.activateOnForeground = true

        await tuberose.autoConnect()

        XCTAssertEqual(fixture.vpn.reads, 1)
        XCTAssertEqual(fixture.vpn.connects, 0)
    }

    func testFailedResetCanBeRetried() async {
        let storage = makeStorage(reset: { throw OpenFailure() })
        let result = await storage.reset()
        XCTAssertEqual(result, .failed)
        XCTAssertEqual(storage.state, .failed)
        XCTAssertTrue(storage.canRetry)
        XCTAssertNil(storage.container)
    }
}

/// Holds an async call open until the test lets it go.
@MainActor
private final class Gate {
    private var waiter: CheckedContinuation<Void, Never>?
    private var observer: CheckedContinuation<Void, Never>?

    func wait() async {
        await withCheckedContinuation { continuation in
            waiter = continuation
            observer?.resume()
            observer = nil
        }
    }

    func entered() async {
        guard waiter == nil else { return }
        await withCheckedContinuation { observer = $0 }
    }

    func open() {
        waiter?.resume()
        waiter = nil
    }
}
