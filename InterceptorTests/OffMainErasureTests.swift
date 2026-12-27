//
//  OffMainErasureTests.swift
//  InterceptorTests
//
//  Erasing never blocks the main actor on a lock another holder keeps, and never waits for it without bound.
//

@testable import Interceptor
@testable import Mudmouth
import XCTest

@MainActor
final class OffMainErasureTests: XCTestCase {
    /// Another open of the lock file excludes the store just as another process does.
    private func holdLock(of store: PluginExecutionDiagnosticsStore) throws -> () -> Void {
        let url = try XCTUnwrap(store.lockURL)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let descriptor = open(url.path, O_CREAT | O_RDWR, 0o600)
        XCTAssertGreaterThanOrEqual(descriptor, 0)
        XCTAssertEqual(flock(descriptor, LOCK_EX | LOCK_NB), 0)
        var isHeld = true
        let release = {
            guard isHeld else { return }
            isHeld = false
            close(descriptor)
        }
        addTeardownBlock { release() }
        return release
    }

    private func makeStore(lockTimeout: TimeInterval = 5) -> PluginExecutionDiagnosticsStore {
        let directory = URL.temporaryDirectory.appending(path: "OffMain-\(UUID().uuidString)", directoryHint: .isDirectory)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        return PluginExecutionDiagnosticsStore(
            fileURL: directory.appending(path: "diagnostics.json"), flushDelay: 60, lockTimeout: lockTimeout,
        ).warmed()
    }

    private let subject = PluginDiagnosticSubject(host: "a.example.com", pluginID: nil)

    func testAClearWaitingForTheLockLeavesTheMainActorFreeAndGivesUp() async throws {
        let store = makeStore()
        store.record(subject, .executed)
        store.flush()
        let release = try holdLock(of: store)
        var isFinished = false
        let started = ContinuousClock.now
        let clearing = Task {
            defer { isFinished = true }
            try await store.clearAsync(timeout: 1)
        }

        // Resuming here while the clear is still waiting is the main actor running.
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertFalse(isFinished)

        await assertThrowsErrorAsync { try await clearing.value } verify: {
            XCTAssertEqual($0 as? SharedStoreLockError, .lockTimeout)
        }
        XCTAssertGreaterThanOrEqual(ContinuousClock.now - started, .seconds(1))
        XCTAssertLessThan(ContinuousClock.now - started, .seconds(4))
        release()
        XCTAssertEqual(store.entries().count, 1, "A clear that gave up erased nothing")
        try await store.clearAsync()
        XCTAssertTrue(store.entries().isEmpty)
    }

    /// A clear queues behind writes and reads of its own store, which therefore give up too.
    func testAWriteThatCannotTakeTheLockGivesUpAndKeepsItsOutcome() throws {
        let store = makeStore(lockTimeout: 0.2)
        let release = try holdLock(of: store)
        store.record(subject, .executed)

        store.flush()
        XCTAssertTrue(store.entries().isEmpty)

        release()
        XCTAssertEqual(store.entries().count, 1)
    }

    func testWithdrawalRevokesAndStopsCaptureWhileTheDiagnosticsAreLocked() async throws {
        let fixture = try TuberoseFixture(testCase: self)
        fixture.vpn.status = .connected
        let release = try holdLock(of: fixture.diagnostics)
        let tuberose = fixture.makeTuberose(requestStop: { fixture.vpn.status = .disconnected })
        var isFinished = false
        let withdrawal = Task {
            defer { isFinished = true }
            return await tuberose.withdrawCaptureConsentAndWait {}
        }

        let deadline = Date.now.addingTimeInterval(3)
        while fixture.vpn.status != .disconnected, Date.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(fixture.vpn.status, .disconnected)
        XCTAssertFalse(tuberose.isConsentGranted)
        XCTAssertFalse(isFinished, "Still waiting to erase the diagnostics")

        release()
        let result = await withdrawal.value
        XCTAssertTrue(result.isComplete)
    }

    func testTheFailureLogIsClearedAwayFromTheMainThread() async throws {
        let fixture = try TuberoseFixture(testCase: self)
        let tuberose = fixture.makeTuberose()

        try await tuberose.clearAllHistory(in: fixture.context)

        XCTAssertEqual(fixture.failures.clears, 1)
        XCTAssertEqual(fixture.failures.clearsOnMainThread, 0)
    }
}
