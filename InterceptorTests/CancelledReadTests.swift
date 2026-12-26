//
//  CancelledReadTests.swift
//  InterceptorTests
//
//  A read for a screen that is leaving gives up its wait for a shared lock at once, instead of holding on into
//  suspension until the lock times out.
//

@testable import Interceptor
@testable import Mudmouth
import os
import SwiftData
import XCTest

final class CancelledReadTests: XCTestCase {
    private var directory: URL!
    private var lockURL: URL!
    private var container: ModelContainer!

    override func setUpWithError() throws {
        directory = URL.temporaryDirectory.appending(path: "Cancelled-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        lockURL = directory.appending(path: "store.lock")
        container = try ModelContainer.open(at: directory.appending(path: "history.sqlite"))
    }

    override func tearDownWithError() throws {
        container = nil
        try FileManager.default.removeItem(at: directory)
    }

    /// Cancels the caller once `read` is waiting for the held lock. Every read here would otherwise wait 5 seconds.
    private func assertCancellationEndsTheWait(
        _ read: @escaping @Sendable () throws -> Void, file: StaticString = #filePath, line: UInt = #line,
    ) async throws {
        let isFinished = OSAllocatedUnfairLock(initialState: false)
        let task = Task {
            defer { isFinished.withLock { $0 = true } }
            try await detachedCancellable(read)
        }
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertFalse(isFinished.withLock { $0 }, "It waits for the lock", file: file, line: line)

        let cancelled = ContinuousClock.now
        task.cancel()
        let result = await task.result

        XCTAssertLessThan(ContinuousClock.now - cancelled, .milliseconds(300), file: file, line: line)
        XCTAssertThrowsError(try result.get(), file: file, line: line) {
            XCTAssertTrue($0 is CancellationError, "\($0)", file: file, line: line)
        }
    }

    func testCancellingAHistoryReadEndsItsWaitForTheLock() async throws {
        try holdLock(at: lockURL)
        let (container, lockURL): (ModelContainer, URL) = (container, lockURL)

        try await assertCancellationEndsTheWait {
            _ = try RecordDetail.load(id: UUID(), in: container, lockURL: lockURL)
        }
        try await assertCancellationEndsTheWait {
            _ = try RecordSummary.load(host: "example.com", in: container, lockURL: lockURL)
        }
        try await assertCancellationEndsTheWait {
            _ = try HostSummary.load(in: container, lockURL: lockURL)
        }
        try await assertCancellationEndsTheWait {
            _ = try TokenRecordScanner.scan(
                Tuberose.tokenHosts, in: container, after: [:], paths: [:], lockURL: lockURL,
            )
        }
    }

    func testAHistoryReadStopsWhenItsPredicateSaysSo() throws {
        try holdLock(at: lockURL)
        let started = ContinuousClock.now
        let isGivenUp = { ContinuousClock.now - started > .milliseconds(100) }

        XCTAssertThrowsError(
            try RecordDetail.load(id: UUID(), in: container, lockURL: lockURL, shouldCancel: isGivenUp),
        ) { XCTAssertTrue($0 is CancellationError, "\($0)") }

        XCTAssertLessThan(ContinuousClock.now - started, .milliseconds(400))
    }

    private func makeStore() -> PluginExecutionDiagnosticsStore {
        PluginExecutionDiagnosticsStore(fileURL: directory.appending(path: "diagnostics.json"), flushDelay: 60).warmed()
    }

    func testCancellingADiagnosticsReadEndsItsWaitForTheLock() async throws {
        let store = makeStore()
        try holdLock(at: XCTUnwrap(store.lockURL))

        try await assertCancellationEndsTheWait { _ = try store.loadEntries() }
    }

    /// The read publishes what is buffered first, which waits for the same lock.
    func testACancelledDiagnosticsReadKeepsWhatWasStillBuffered() async throws {
        let store = makeStore()
        store.record(PluginDiagnosticSubject(host: "example.com", pluginID: nil), .executed)
        store.waitForBufferedRecords()
        let descriptor = try open(XCTUnwrap(store.lockURL).path, O_CREAT | O_RDWR, 0o600)
        XCTAssertGreaterThanOrEqual(descriptor, 0)
        XCTAssertEqual(flock(descriptor, LOCK_EX | LOCK_NB), 0)

        try await assertCancellationEndsTheWait { _ = try store.loadEntries() }

        close(descriptor)
        XCTAssertEqual(store.entries().map(\.host), ["example.com"])
    }

    func testEntriesStopWhenItsPredicateSaysSo() throws {
        let store = makeStore()
        try holdLock(at: XCTUnwrap(store.lockURL))
        let started = ContinuousClock.now

        let entries = store.entries { ContinuousClock.now - started > .milliseconds(100) }

        XCTAssertTrue(entries.isEmpty)
        XCTAssertLessThan(ContinuousClock.now - started, .milliseconds(400))
    }
}
