//
//  PluginExecutionDiagnosticsReadTests.swift
//  InterceptorTests
//
//  Outcomes that cannot be read are not reported as none.
//

import Foundation
@testable import Interceptor
import Mudmouth
import os
import XCTest

extension PluginExecutionDiagnosticsStoreTests {
    private func assertUnreadable(
        _ store: PluginExecutionDiagnosticsStore, with expected: PluginExecutionDiagnosticsError,
        file: StaticString = #filePath, line: UInt = #line,
    ) {
        XCTAssertThrowsError(try store.loadEntries(), file: file, line: line) {
            XCTAssertEqual($0 as? PluginExecutionDiagnosticsError, expected, file: file, line: line)
        }
        XCTAssertTrue(store.entries().isEmpty, file: file, line: line)
    }

    /// Holds the lock as another process would, until the returned closure is called.
    private func holdReleasableLock(of store: PluginExecutionDiagnosticsStore) throws -> () -> Void {
        let url = try XCTUnwrap(store.lockURL)
        let descriptor = open(url.path, O_CREAT | O_RDWR, 0o600)
        XCTAssertGreaterThanOrEqual(descriptor, 0)
        XCTAssertEqual(flock(descriptor, LOCK_EX | LOCK_NB), 0)
        return { close(descriptor) }
    }

    func testOutcomesStayBufferedUntilAPublicationSucceeds() throws {
        let store = PluginExecutionDiagnosticsStore(fileURL: fileURL, flushDelay: 60, lockTimeout: 0.2).warmed()
        store.record(subject("a.example.com"), .executed)
        store.waitForBufferedRecords()
        let release = try holdReleasableLock(of: store)

        store.flush()

        XCTAssertEqual(store.publicationError as? SharedStoreLockError, .lockTimeout)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fileURL.path))
        release()
        store.record(subject("a.example.com"), .executed)
        store.flush()
        XCTAssertNil(store.publicationError)
        XCTAssertEqual(try store.loadEntries().map(\.counts), [["executed": 2]])
    }

    func testOutcomesSurviveAWriteThatFailsUnderTheLock() throws {
        let store = PluginExecutionDiagnosticsStore(fileURL: fileURL, flushDelay: 60).warmed()
        store.record(subject("a.example.com"), .executed)
        store.flush()
        store.record(subject("b.example.com"), .executed)
        store.waitForBufferedRecords()
        // A directory that is not empty cannot be replaced by the file.
        try FileManager.default.removeItem(at: fileURL)
        try FileManager.default.createDirectory(at: fileURL.appending(path: "blocker"), withIntermediateDirectories: true)

        store.flush()

        XCTAssertNotNil(store.publicationError)
        try FileManager.default.removeItem(at: fileURL)
        store.flush()
        XCTAssertNil(store.publicationError)
        // A new `URL`: this one still remembers being a directory.
        let reader = PluginExecutionDiagnosticsStore(fileURL: URL(filePath: fileURL.path))
        XCTAssertEqual(try reader.loadEntries().map(\.host), ["b.example.com"])
    }

    func testAPublicationNeverReplacesAFileItCannotRead() throws {
        let store = PluginExecutionDiagnosticsStore(fileURL: fileURL, flushDelay: 60).warmed()
        store.record(subject("published.example.com"), .executed)
        store.flush()
        let published = try Data(contentsOf: fileURL)
        let path = fileURL.path
        XCTAssertEqual(chmod(path, 0), 0)
        addTeardownBlock { chmod(path, 0o600) }

        store.record(subject("buffered.example.com"), .executed)
        store.flush()

        XCTAssertEqual((store.publicationError as? CocoaError)?.code, .fileReadNoPermission)
        XCTAssertEqual(chmod(path, 0o600), 0)
        XCTAssertEqual(try Data(contentsOf: fileURL), published)
        store.flush()
        XCTAssertNil(store.publicationError)
        XCTAssertEqual(try store.loadEntries().map(\.host).sorted(), ["buffered.example.com", "published.example.com"])
    }

    /// Polls often enough to act between two retries.
    private func poll(_ condition: () -> Bool) -> Bool {
        let deadline = ContinuousClock.now + .seconds(20)
        while !condition() {
            guard ContinuousClock.now < deadline else { return false }
            usleep(10_000)
        }
        return true
    }

    func testAFailedPublicationIsRetriedWithoutAnotherRecord() throws {
        // Retried 0.4, 0.8 and 1.6 seconds after the failures before.
        let store = PluginExecutionDiagnosticsStore(fileURL: fileURL, flushDelay: 0.2, lockTimeout: 0.1).warmed()
        try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        let release = try holdReleasableLock(of: store)
        store.record(subject("a.example.com"), .executed)
        XCTAssertTrue(poll { store.publicationError != nil })

        release()

        XCTAssertTrue(poll { FileManager.default.fileExists(atPath: fileURL.path) })
        XCTAssertEqual(try store.loadEntries().map(\.counts), [["executed": 1]])
    }

    /// A stop cannot wait out the lock, not even behind a publication that is already waiting for it.
    func testAFlushWithATimeoutCutsShortAQueuedPublicationsWaitForTheLock() throws {
        let store = PluginExecutionDiagnosticsStore(fileURL: fileURL, flushDelay: 0.05).warmed()
        try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        let release = try holdReleasableLock(of: store)
        store.record(subject("a.example.com"), .executed)
        store.waitForBufferedRecords()
        // Long enough for the scheduled publication to be waiting for the lock, for up to 5 seconds.
        usleep(500_000)

        let started = ContinuousClock.now
        store.flush(timeout: .milliseconds(300))

        // Well short of the two waits of 5 seconds each.
        XCTAssertLessThan(ContinuousClock.now - started, .seconds(2))
        XCTAssertFalse(FileManager.default.fileExists(atPath: fileURL.path))
        release()
        // The deadline ended with its flush, so what stayed buffered is published.
        store.flush()
        XCTAssertNil(store.publicationError)
        XCTAssertEqual(try store.loadEntries().map(\.counts), [["executed": 1]])
    }

    /// Withdrawn without the files being erased, as when the erasure fails.
    func testAPublicationWaitingForTheLockWritesNothingOnceConsentIsWithdrawn() throws {
        let consent = OSAllocatedUnfairLock(initialState: true)
        let isWatched = OSAllocatedUnfairLock(initialState: false)
        let asked = DispatchSemaphore(value: 0)
        let store = PluginExecutionDiagnosticsStore(fileURL: fileURL, flushDelay: 60, isRecordingAllowed: {
            let isAllowed = consent.withLock { $0 }
            if isWatched.withLock({ $0 }) { asked.signal() }
            return isAllowed
        }).warmed()
        store.record(subject("a.example.com"), .executed)
        store.waitForBufferedRecords()
        let release = try holdReleasableLock(of: store)
        isWatched.withLock { $0 = true }
        let flushed = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
            store.flush()
            flushed.signal()
        }
        // Admitted by the check ahead of the lock, which it now waits for.
        XCTAssertEqual(asked.wait(timeout: .now() + 4), .success)

        consent.withLock { $0 = false }
        release()

        XCTAssertEqual(flushed.wait(timeout: .now() + 10), .success)
        XCTAssertNil(store.publicationError)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fileURL.path))
        // Dropped rather than kept for when consent is given again.
        consent.withLock { $0 = true }
        store.flush()
        XCTAssertEqual(try store.loadEntries(), [])
    }

    func testAFlushWithATimeoutReturnsWhileTheQueueIsStalled() throws {
        let queue = DispatchQueue(label: "PluginExecutionDiagnosticsStoreTests.stalled")
        let store = PluginExecutionDiagnosticsStore(fileURL: fileURL, flushDelay: 60, queue: queue).warmed()
        store.record(subject("a.example.com"), .executed)
        store.waitForBufferedRecords()
        let stall = DispatchSemaphore(value: 0)
        defer { stall.signal() }
        // Bounded, so that a flush which waits for the queue fails rather than hangs.
        queue.async { _ = stall.wait(timeout: .now() + 5) }

        let started = ContinuousClock.now
        store.flush(timeout: .milliseconds(200))

        XCTAssertLessThan(ContinuousClock.now - started, .seconds(1))
        XCTAssertFalse(FileManager.default.fileExists(atPath: fileURL.path))
        stall.signal()
        store.flush()
        XCTAssertEqual(try store.loadEntries().map(\.counts), [["executed": 1]])
    }

    func testAFlushWithATimeoutReturnsWhileTheFilesystemIsSlow() throws {
        let store = PluginExecutionDiagnosticsStore(fileURL: fileURL, flushDelay: 60).warmed()
        let stall = DispatchSemaphore(value: 0)
        defer { stall.signal() }
        // Only the first publication is slow: it takes 2 seconds under the lock.
        let isSlow = OSAllocatedUnfairLock(initialState: true)
        store.willPublish.withLock {
            $0 = {
                let wasSlow = isSlow.withLock { slow in
                    defer { slow = false }
                    return slow
                }
                if wasSlow { _ = stall.wait(timeout: .now() + 2) }
            }
        }
        store.record(subject("a.example.com"), .executed)
        store.waitForBufferedRecords()

        let started = ContinuousClock.now
        store.flush(timeout: .milliseconds(200))

        XCTAssertLessThan(ContinuousClock.now - started, .milliseconds(600))
        XCTAssertFalse(isSlow.withLock { $0 }, "The publication was under way")
        XCTAssertFalse(FileManager.default.fileExists(atPath: fileURL.path))
        // Waits for the slow publication, which loses nothing by having outlasted its flush.
        store.flush()
        XCTAssertNil(store.publicationError)
        XCTAssertEqual(try store.loadEntries().map(\.counts), [["executed": 1]])
    }

    func testAMissingFileReadsAsNoOutcomes() throws {
        XCTAssertEqual(try PluginExecutionDiagnosticsStore(fileURL: fileURL).loadEntries(), [])
        XCTAssertEqual(try PluginExecutionDiagnosticsStore(storage: .disabled).loadEntries(), [])
    }

    func testAnUnreachableContainerThrowsRatherThanReadAsEmpty() {
        assertUnreadable(PluginExecutionDiagnosticsStore(storage: .unavailable), with: .storageUnavailable)
        assertUnreadable(PluginExecutionDiagnosticsStore(sharedFileURL: { nil }), with: .storageUnavailable)
    }

    func testALockTimeoutThrowsRatherThanReadAsEmpty() throws {
        let store = PluginExecutionDiagnosticsStore(fileURL: fileURL, flushDelay: 60, lockTimeout: 0.2).warmed()
        store.record(subject("a.example.com"), .executed)
        store.flush()
        try holdLock(at: XCTUnwrap(store.lockURL))

        XCTAssertThrowsError(try store.loadEntries()) {
            XCTAssertEqual($0 as? SharedStoreLockError, .lockTimeout)
        }
        XCTAssertTrue(store.entries().isEmpty)
    }

    func testADamagedFileThrowsRatherThanReadAsEmptyUntilItIsReplaced() throws {
        let marker = fileURL.appendingPathExtension("cleared")
        let damages = [("malformed", Data("{".utf8)), ("oversized", Data(repeating: 0x20, count: 256 * 1_024 + 1))]
        for (name, damage) in damages {
            for hasMarker in [true, false] {
                try? FileManager.default.removeItem(at: fileURL.deletingLastPathComponent())
                let store = PluginExecutionDiagnosticsStore(fileURL: fileURL, flushDelay: 60).warmed()
                try store.clear()
                if !hasMarker { try FileManager.default.removeItem(at: marker) }
                try damage.write(to: fileURL)

                XCTAssertThrowsError(try store.loadEntries(), "\(name) \(hasMarker)") {
                    XCTAssertEqual($0 as? PluginExecutionDiagnosticsError, .damagedFile, "\(name) \(hasMarker)")
                }
                // A publication still replaces it. Without the marker, the first one only has a new epoch started.
                store.record(subject("later.example.com"), .executed)
                store.waitForBufferedRecords()
                store.record(subject("later.example.com"), .executed)
                XCTAssertEqual(try store.loadEntries().map(\.host), ["later.example.com"], "\(name) \(hasMarker)")
            }
        }
    }

    func testTheRowKeepsAnOutcomeThroughATransientFailureOnly() {
        let shown = PluginLastOutcomeState.loaded(entry("a.example.com", nil, at: 10))
        let busy = Result<PluginDiagnosticEntry?, any Error>.failure(SharedStoreLockError.lockTimeout)
        XCTAssertEqual(shown.applying(busy), shown)
        XCTAssertEqual(PluginLastOutcomeState.loading.applying(busy), .unreadable)
        XCTAssertEqual(PluginLastOutcomeState.loaded(nil).applying(busy), .unreadable)
        XCTAssertEqual(PluginLastOutcomeState.unreadable.applying(busy), .unreadable)

        for error in [PluginExecutionDiagnosticsError.damagedFile, .storageUnavailable] {
            XCTAssertEqual(shown.applying(.failure(error)), .unreadable)
        }
        XCTAssertEqual(shown.applying(.failure(CancellationError())), shown)
        XCTAssertEqual(PluginLastOutcomeState.unreadable.applying(.success(nil)), .loaded(nil))
    }

    func testTheReadFailuresAreDescribedInBothLanguages() throws {
        for language in ["en", "ja"] {
            let path = try XCTUnwrap(Bundle.main.path(forResource: language, ofType: "lproj"))
            let bundle = try XCTUnwrap(Bundle(path: path))
            for key in ["PLUGIN_DIAGNOSTICS_DAMAGED", "PLUGIN_RESULT_UNREADABLE"] {
                XCTAssertNotEqual(bundle.localizedString(forKey: key, value: "missing", table: nil), "missing", "\(language) \(key)")
            }
        }
    }
}
