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

    /// The open closure reads it off the main actor, only while the test awaits that open.
    private final class Store: @unchecked Sendable {
        var failsToOpen = true
        var resets = 0
        var stops = 0
        var onReset: () -> Void = {}
    }

    private let store = Store()
    private let vpn = FakeVPN()
    private let failures = FakeFailures()
    private var partialFailures: [String] = []
    /// The status cannot be read for as long as this is set.
    private var isStatusUnavailable = false

    /// Over defaults of its own, so that no test leaves a marker in the app's.
    private func makeErasureLedger() -> HistoryErasureLedger {
        let suite = "InterceptorTests.\(UUID().uuidString)"
        addTeardownBlock { UserDefaults().removePersistentDomain(forName: suite) }
        return HistoryErasureLedger(marker: HistoryErasureMarker(defaults: UserDefaults(suiteName: suite) ?? .standard))
    }

    /// Returns once the first open has settled.
    private func makeStorage(reset: (@MainActor () throws -> Void)? = nil) async -> HistoryStorage {
        let storage = HistoryStorage(
            open: { [store] in
                if store.failsToOpen { throw OpenFailure() }
                let configuration = ModelConfiguration(isStoredInMemoryOnly: true, groupContainer: .none, cloudKitDatabase: .none)
                return try ModelContainer(for: RecordGroup.self, Record.self, configurations: configuration)
            },
            reset: { [store] _ in
                if let reset { return try reset() }
                store.onReset()
                store.resets += 1
                store.failsToOpen = false
            },
            failures: failures.source,
            onPartialResetFailure: { [self] in partialFailures.append($0) },
            stopCapture: { [store] in store.stops += 1 },
            erasures: makeErasureLedger(),
            checkVPNStatus: { [self] in
                isStatusUnavailable ? .unavailable : await .status(vpn.source.current())
            },
            waiter: vpn.waiter,
        )
        await storage.waitForOpen()
        return storage
    }

    func testResetRefusesWhileTheTunnelIsActive() async {
        let storage = await makeStorage()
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
        let storage = await makeStorage()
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
        let storage = await makeStorage()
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
        XCTAssertEqual(failures.clears, 1)
        XCTAssertEqual(partialFailures, [])
    }

    /// The store is already gone when the failures are cleared, so the app opens and only they are reported.
    func testAResetThatCannotClearTheFailureLogStillOpensTheStore() async throws {
        let directory = URL.temporaryDirectory.appending(path: "partial-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        let storeURL = directory.appending(path: "Mudmouth.sqlite")
        try Data("damaged".utf8).write(to: storeURL)
        let storage = await makeStorage(reset: { [store] in
            try ModelContainer.resetSharedStore(in: SharedContainerCache(), directory: directory)
            store.failsToOpen = false
        })
        let clearError = CocoaError(.fileWriteNoPermission)
        failures.clearError = clearError

        let result = await storage.reset()

        XCTAssertFalse(FileManager.default.fileExists(atPath: storeURL.path))
        XCTAssertEqual(result, .completed)
        XCTAssertEqual(storage.state, .ready)
        XCTAssertNotNil(storage.container)
        XCTAssertNil(storage.failure)
        let expected = DataErasureFailure(failures: [(.failureLog, clearError)]).localizedDescription
        XCTAssertEqual(partialFailures, [expected])
        XCTAssertTrue(expected.contains(DataErasureFailure.Part.failureLog.title))
        XCTAssertFalse(expected.contains(DataErasureFailure.Part.history.title))
    }

    func testResetProceedsWithoutAVPNConfiguration() async {
        vpn.status = .invalid
        let storage = await makeStorage()
        let result = await storage.reset()
        XCTAssertEqual(result, .completed)
    }

    func testRetryAndASecondResetAreRefusedWhileResetting() async {
        let gate = MainActorGate()
        let slow = HistoryStorage(
            open: { throw OpenFailure() },
            reset: { _ in },
            failures: failures.source,
            stopCapture: {},
            erasures: makeErasureLedger(),
            checkVPNStatus: {
                await gate.wait()
                return .status(.disconnected)
            },
        )
        await slow.waitForOpen()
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
        let storage = await makeStorage()
        store.failsToOpen = false

        storage.retry()

        XCTAssertEqual(storage.state, .retrying)
        XCTAssertFalse(storage.canReset)
        XCTAssertFalse(storage.canRetry)
        await storage.waitForOpen()
        XCTAssertEqual(storage.state, .ready)
        let result = await storage.reset()
        XCTAssertEqual(result, .refused, "An open store is never erased here")
        XCTAssertEqual(store.resets, 0)
    }

    func testAutoConnectSkipsWhileStorageRecoveryIsActive() async throws {
        let storage = await makeStorage()
        let fixture = try TuberoseFixture(testCase: self)
        let tuberose = fixture.makeTuberose(isStorageRecoveryActive: { storage.state != .ready })
        tuberose.activateOnForeground = true

        await tuberose.autoConnect()
        XCTAssertEqual(storage.state, .failed)
        XCTAssertEqual(fixture.vpn.connects, 0)

        store.failsToOpen = false
        storage.retry()
        await storage.waitForOpen()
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
        let storage = await makeStorage(reset: { throw OpenFailure() })
        let result = await storage.reset()
        XCTAssertEqual(result, .failed)
        XCTAssertEqual(storage.state, .failed)
        XCTAssertTrue(storage.canRetry)
        XCTAssertNil(storage.container)
        XCTAssertEqual(failures.clears, 0, "Nothing else is cleared while the store could not be erased")
        XCTAssertEqual(partialFailures, [])
    }
}
