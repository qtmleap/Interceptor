//
//  ErasureMarkerTests.swift
//  InterceptorTests
//
//  The mark of an erasure stays until everything that was asked to be deleted is.
//

@testable import Interceptor
@testable import Mudmouth
import SwiftData
import XCTest

@MainActor
final class ErasureMarkerTests: XCTestCase {
    private let splatoon = "app.splatoon2.nintendo.net"
    private let other = "api.lp1.av5ja.srv.nintendo.net"

    private var savedData: String {
        String(localized: "SAVED_DATA_ERASURE_INCOMPLETE")
    }

    private var history: String {
        String(localized: "HISTORY_ERASURE_INCOMPLETE")
    }

    private func makeFixture(records: Int = 1) throws -> TuberoseFixture {
        let fixture = try TuberoseFixture(testCase: self)
        for index in 0 ..< records {
            try fixture.insertSplatoon2Record(session: "\(index)")
        }
        fixture.storage.local[splatoon] = try TokenFixture.token(host: splatoon)
        return fixture
    }

    private func count(in fixture: TuberoseFixture) throws -> Int {
        try ModelContext(fixture.container).fetchCount(FetchDescriptor<Record>())
    }

    private func relaunched(_ fixture: TuberoseFixture) -> Tuberose {
        fixture.makeTuberose(observeLifecycle: true, notifications: NotificationCenter())
    }

    private func assertMarked(
        _ scope: ErasureScope, _ message: String, in fixture: TuberoseFixture, file: StaticString = #filePath,
        line: UInt = #line,
    ) {
        let next = relaunched(fixture)
        XCTAssertEqual(next.erasureMarker.scope, scope, file: file, line: line)
        XCTAssertEqual(next.pendingDataErasureError, message, file: file, line: line)
    }

    private func wait(until isMet: () throws -> Bool) async throws {
        let began = ContinuousClock.now
        while try !isMet(), ContinuousClock.now - began < .seconds(3) {
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertTrue(try isMet())
    }

    private func failedParts(_ operation: () async throws -> Void) async -> [DataErasureFailure.Part]? {
        var parts: [DataErasureFailure.Part]?
        await assertThrowsErrorAsync(operation) { parts = ($0 as? DataErasureFailure)?.failures.map(\.part) }
        return parts
    }

    func testAnExpirationDuringTheHistoryLeavesTheTokensDeletedAndTheSavedDataMarked() async throws {
        let fixture = try makeFixture(records: 10)
        let total = try count(in: fixture)
        fixture.diagnostics.record(PluginDiagnosticSubject(host: "a.example.com", pluginID: nil), .executed)
        let task = ControlledBackgroundTask()
        let tuberose = fixture.makeTuberose()
        tuberose.backgroundTasks = task.source
        let (saves, storage) = (Counter(), fixture.storage)
        let tokensAtFirstSave = Counter()
        tuberose.historySave = { context in
            if saves.increment() == 1, storage.local.isEmpty { tokensAtFirstSave.increment() }
            if saves.value == 2 {
                DispatchQueue.main.async { MainActor.assumeIsolated { task.expire() } }
                Thread.sleep(forTimeInterval: 0.3)
            }
            try context.save()
        }

        let parts = await failedParts { try await tuberose.clearAllCapturedData(in: fixture.context) }

        XCTAssertEqual(parts, [.history, .diagnostics])
        XCTAssertEqual(tokensAtFirstSave.value, 1, "The tokens go before the history")
        XCTAssertTrue(fixture.storage.local.isEmpty)
        XCTAssertEqual(try count(in: fixture), total - HistoryEraser.batchSize)
        XCTAssertEqual(task.heldWhenEnded.count, 1, "One background task for all of it")
        XCTAssertNotEqual(savedData, "SAVED_DATA_ERASURE_INCOMPLETE")
        assertMarked(.allSavedData, savedData, in: fixture)

        let next = relaunched(fixture)
        next.pendingDataErasure = nil
        try await next.clearAllHistory(in: fixture.context)

        XCTAssertEqual(try count(in: fixture), 0)
        assertMarked(.allSavedData, savedData, in: fixture)

        try await next.clearAllCapturedData(in: fixture.context)

        XCTAssertNil(next.erasureMarker.scope)
        XCTAssertNil(relaunched(fixture).pendingDataErasureError)
    }

    func testAFailureLogThatCannotBeClearedKeepsTheMarkAfterTheRecordsAreDeleted() async throws {
        let fixture = try makeFixture()
        fixture.failures.clearError = CocoaError(.fileWriteNoPermission)
        let tuberose = fixture.makeTuberose()

        let parts = await failedParts { try await tuberose.clearAllHistory(in: fixture.context) }

        XCTAssertEqual(parts, [.failureLog])
        XCTAssertEqual(try count(in: fixture), 0)
        assertMarked(.history, history, in: fixture)
    }

    func testATokenThatCannotBeDeletedKeepsTheSavedDataMarked() async throws {
        let fixture = try makeFixture()
        fixture.storage.local[other] = try TokenFixture.token(host: other)
        fixture.storage.deleteErrorHosts = [other]
        let tuberose = fixture.makeTuberose()

        let parts = await failedParts { try await tuberose.clearAllCapturedData(in: fixture.context) }

        XCTAssertEqual(parts, [.tokens])
        XCTAssertEqual(try count(in: fixture), 0)
        assertMarked(.allSavedData, savedData, in: fixture)
    }

    func testAnExpirationWhileTheDiagnosticsWaitForTheirLockEndsTheWaitAndKeepsTheMark() async throws {
        let fixture = try makeFixture()
        let task = ControlledBackgroundTask()
        let tuberose = fixture.makeTuberose()
        tuberose.backgroundTasks = task.source
        try holdLock(at: XCTUnwrap(fixture.diagnostics.lockURL))

        let deletion = Task { try await tuberose.clearAllCapturedData(in: fixture.context) }
        try await wait { try count(in: fixture) == 0 }
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(task.heldWhenEnded, [], "The task covers the diagnostics too")
        let expired = ContinuousClock.now
        task.expire()

        let parts = await failedParts { try await deletion.value }
        XCTAssertEqual(parts, [.diagnostics])
        XCTAssertLessThan(ContinuousClock.now - expired, .seconds(1))
        XCTAssertEqual(task.heldWhenEnded.count, 1)
        assertMarked(.allSavedData, savedData, in: fixture)
    }

    func testDiagnosticsThatCannotBeErasedKeepTheSavedDataMarked() async throws {
        let fixture = try makeFixture()
        let tuberose = fixture.makeTuberose(diagnostics: PluginExecutionDiagnosticsStore(storage: .unavailable))

        let parts = await failedParts { try await tuberose.clearAllCapturedData(in: fixture.context) }

        XCTAssertEqual(parts, [.diagnostics])
        assertMarked(.allSavedData, savedData, in: fixture)
    }

    func testAResetThatCannotClearTheFailureLogKeepsTheMark() async throws {
        let fixture = try makeFixture()
        var reported: [String] = []
        let task = ControlledBackgroundTask()
        let storage = fixture.makeHistory(onPartialResetFailure: { reported.append($0) }, backgroundTasks: task.source)
        await storage.waitForOpen()
        storage.simulateStoreFailure()
        fixture.failures.clearError = CocoaError(.fileWriteNoPermission)

        let result = await storage.reset()

        XCTAssertEqual(result, .completed)
        XCTAssertEqual(reported.count, 1)
        XCTAssertEqual(task.heldWhenEnded.count, 1)
        assertMarked(.history, history, in: fixture)

        fixture.failures.clearError = nil
        storage.simulateStoreFailure()
        _ = await storage.reset()

        XCTAssertNil(fixture.makeErasureLedger().marker.scope)
    }

    func testAResetWithoutBackgroundTimeDeletesNothing() async throws {
        let fixture = try makeFixture()
        let task = ControlledBackgroundTask()
        task.isRefusing = true
        let erasures = fixture.makeErasureLedger()
        let refused = HistoryStorage(
            open: { [container = fixture.container] in container },
            reset: { try await HistoryStorage.erasePersistedStore(in: $0) { _ in XCTFail("Erased without background time") } },
            failures: fixture.failures.source, stopCapture: {}, erasures: erasures, backgroundTasks: task.source,
            checkVPNStatus: { .status(.disconnected) },
        )
        await refused.waitForOpen()
        refused.simulateStoreFailure()

        let result = await refused.reset()

        XCTAssertEqual(result, .failed)
        XCTAssertEqual(fixture.failures.clears, 0)
        XCTAssertEqual(erasures.marker.scope, .history)
    }

    func testAnEarlierErasureDoesNotClearTheMarkWhileALaterOneRuns() async throws {
        let fixture = try makeFixture()
        let tuberose = fixture.makeTuberose()
        let gate = DispatchSemaphore(value: 0)
        defer { gate.signal() }
        // Bounded, so that a failure cannot hang.
        fixture.failures.onClear = { number in
            if number == 2 { _ = gate.wait(timeout: .now() + 10) }
        }
        let descriptor = open(fixture.lockURL.path, O_CREAT | O_RDWR, 0o600)
        defer { close(descriptor) }
        XCTAssertEqual(flock(descriptor, LOCK_EX | LOCK_NB), 0)

        let earlier = Task { try await tuberose.clearAllHistory(in: fixture.context) }
        try await wait { fixture.failures.clears == 1 }
        let later = Task { try await tuberose.clearAllHistory(in: fixture.context) }
        try await wait { fixture.failures.clears == 2 }
        flock(descriptor, LOCK_UN)
        try await earlier.value

        XCTAssertEqual(try count(in: fixture), 0)
        XCTAssertEqual(tuberose.erasureMarker.scope, .history)
        tuberose.didBecomeActiveNotification()
        XCTAssertNil(tuberose.pendingDataErasureError, "Not while one is running")

        gate.signal()
        try await later.value

        XCTAssertNil(tuberose.erasureMarker.scope)
    }
}

/// The diagnostics go last, so they are what meets the end of the background time.
extension ErasureMarkerTests {
    /// Diagnostics with one outcome on disk, at a URL the test can look at.
    private func writtenDiagnostics(queue: DispatchQueue = DispatchQueue(label: "ErasureMarkerTests.diagnostics"))
        -> (store: PluginExecutionDiagnosticsStore, directory: URL)
    {
        let directory = URL.temporaryDirectory.appending(path: "diagnostics-\(UUID().uuidString)")
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        let store = PluginExecutionDiagnosticsStore(
            fileURL: directory.appending(path: "diagnostics.json"), flushDelay: 60, queue: queue,
        ).warmed()
        store.record(PluginDiagnosticSubject(host: "a.example.com", pluginID: nil), .executed)
        store.flush()
        return (store, directory)
    }

    /// Every file in `directory` but the lock.
    private func contents(of directory: URL) throws -> [String: Data] {
        let names = try FileManager.default.contentsOfDirectory(atPath: directory.path).filter { !$0.hasSuffix(".lock") }
        return try Dictionary(uniqueKeysWithValues: names.map { try ($0, Data(contentsOf: directory.appending(path: $0))) })
    }

    private func assertOnlyDiagnosticsInterrupted(_ deletion: Task<Void, any Error>, line: UInt = #line) async {
        await assertThrowsErrorAsync({ try await deletion.value }, verify: {
            let failures = ($0 as? DataErasureFailure)?.failures
            XCTAssertEqual(failures?.map(\.part), [.diagnostics], line: line)
            XCTAssertTrue(failures?.first?.error is HistoryEraser.Interrupted, line: line)
        }, line: line)
    }

    func testDiagnosticsAreNotBegunWithinTheBackgroundTimeMargin() async throws {
        let fixture = try makeFixture()
        let queue = DispatchQueue(label: "ErasureMarkerTests.held")
        let diagnostics = writtenDiagnostics(queue: queue)
        let written = try contents(of: diagnostics.directory)
        XCTAssertFalse(written.isEmpty)
        let gate = DispatchSemaphore(value: 0)
        defer { gate.signal() }
        // Holds the clear back until the time is short. Bounded, so that a failure cannot hang.
        queue.async { _ = gate.wait(timeout: .now() + 10) }
        let task = ControlledBackgroundTask()
        let tuberose = fixture.makeTuberose(diagnostics: diagnostics.store)
        tuberose.backgroundTasks = task.source

        let deletion = Task { try await tuberose.clearAllCapturedData(in: fixture.context) }
        try await wait { try count(in: fixture) == 0 }
        try await Task.sleep(for: .milliseconds(200))
        task.remaining = HistoryEraser.backgroundTimeMargin - 1
        // The time left is sampled.
        try await Task.sleep(for: .milliseconds(600))
        gate.signal()

        await assertOnlyDiagnosticsInterrupted(deletion)
        XCTAssertEqual(try contents(of: diagnostics.directory), written)
        assertMarked(.allSavedData, savedData, in: fixture)
    }

    func testLittleBackgroundTimeLeftEndsTheWaitForTheDiagnosticsLock() async throws {
        let fixture = try makeFixture()
        let diagnostics = writtenDiagnostics()
        let written = try contents(of: diagnostics.directory)
        let task = ControlledBackgroundTask()
        let tuberose = fixture.makeTuberose(diagnostics: diagnostics.store)
        tuberose.backgroundTasks = task.source
        try holdLock(at: XCTUnwrap(diagnostics.store.lockURL))

        let deletion = Task { try await tuberose.clearAllCapturedData(in: fixture.context) }
        try await wait { try count(in: fixture) == 0 }
        try await Task.sleep(for: .milliseconds(200))
        let shortened = ContinuousClock.now
        task.remaining = HistoryEraser.backgroundTimeMargin - 1

        await assertOnlyDiagnosticsInterrupted(deletion)
        XCTAssertLessThan(ContinuousClock.now - shortened, .seconds(2))
        XCTAssertEqual(try contents(of: diagnostics.directory), written)
        assertMarked(.allSavedData, savedData, in: fixture)
    }

    func testTimeThatRunsOutAsTheDiagnosticsLockIsTakenLeavesTheFiles() async throws {
        let diagnostics = writtenDiagnostics()
        let written = try contents(of: diagnostics.directory)
        let asks = Counter()

        // Time left on the way to the lock, and none once it is held.
        await assertThrowsErrorAsync {
            try await diagnostics.store.clearAsync(shouldCancel: { asks.increment() > 1 })
        } verify: { XCTAssertEqual($0 as? SharedStoreLockError, .cancelled) }

        XCTAssertEqual(asks.value, 2)
        XCTAssertEqual(try contents(of: diagnostics.directory), written)
    }
}

/// The rules of the ledger, without anything to erase.
extension ErasureMarkerTests {
    func testALaterFailureIsNotAnsweredByAnEarlierSuccess() throws {
        let ledger = try TuberoseFixture(testCase: self).makeErasureLedger()
        let earlier = ledger.begin(.history)
        let later = ledger.begin(.history)

        ledger.finish(later, succeeded: false)
        ledger.finish(earlier, succeeded: true)

        XCTAssertEqual(ledger.marker.scope, .history)
        ledger.finish(ledger.begin(.history), succeeded: true)
        XCTAssertNil(ledger.marker.scope)
    }

    func testAWiderSuccessCoversANarrowerOneThatEndsAfterIt() throws {
        let ledger = try TuberoseFixture(testCase: self).makeErasureLedger()
        let wider = ledger.begin(.allSavedData)
        let narrower = ledger.begin(.history)

        ledger.finish(wider, succeeded: true)
        XCTAssertEqual(ledger.marker.scope, .allSavedData, "Another is still running")
        ledger.finish(narrower, succeeded: true)

        XCTAssertNil(ledger.marker.scope)
    }

    func testANarrowerSuccessNeverClearsAWiderMarkAlsoAfterARelaunch() throws {
        let fixture = try TuberoseFixture(testCase: self)
        let ledger = fixture.makeErasureLedger()
        ledger.finish(ledger.begin(.allSavedData), succeeded: false)

        ledger.finish(ledger.begin(.history), succeeded: true)
        XCTAssertEqual(ledger.marker.scope, .allSavedData)

        let next = fixture.makeErasureLedger()
        next.finish(next.begin(.history), succeeded: true)
        XCTAssertEqual(next.marker.scope, .allSavedData)
    }

    /// Earlier versions stored a flag, which was about the history.
    func testTheMarkOfAnEarlierVersionReadsAsTheHistory() throws {
        let fixture = try TuberoseFixture(testCase: self)
        fixture.preferences.set(true, forKey: "HISTORY_ERASURE_INCOMPLETE")
        let marker = HistoryErasureMarker(defaults: fixture.preferences)

        XCTAssertEqual(marker.scope, .history)
        marker.set(.allSavedData)
        marker.set(.history)
        XCTAssertEqual(marker.scope, .allSavedData, "Never narrowed")
    }
}
