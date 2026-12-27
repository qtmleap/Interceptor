//
//  PluginExecutionDiagnosticsStallTests.swift
//  InterceptorTests
//
//  Recording never waits for the files, and a clear still erases what was submitted before it.
//

import Foundation
@testable import Interceptor
import os
import XCTest

extension PluginExecutionDiagnosticsStoreTests {
    func testRecordReturnsWhileTheClearCannotBeReadAndStaysErasedByAClear() throws {
        let tunnel = PluginExecutionDiagnosticsStore(fileURL: fileURL, flushDelay: 60).warmed()
        let app = PluginExecutionDiagnosticsStore(fileURL: fileURL, flushDelay: 60).warmed()
        tunnel.waitForBufferedRecords()
        let isStalled = OSAllocatedUnfairLock(initialState: true)
        let entered = DispatchSemaphore(value: 0)
        let resumed = DispatchSemaphore(value: 0)
        tunnel.willReadClear.withLock {
            $0 = {
                guard isStalled.withLock({ $0 }) else { return }
                entered.signal()
                // Bounded, so that a `record` reading on its own thread fails the test instead of hanging it.
                _ = resumed.wait(timeout: .now() + 5)
            }
        }
        let started = ContinuousClock.now

        tunnel.record(subject("reading.example.com"), .executed)
        XCTAssertEqual(entered.wait(timeout: .now() + 5), .success)
        tunnel.record(subject("queued.example.com"), .executed)

        XCTAssertLessThan(ContinuousClock.now - started, .seconds(2))
        try app.clear()
        tunnel.record(subject("after.example.com"), .executed)
        isStalled.withLock { $0 = false }
        resumed.signal()
        tunnel.flush()

        XCTAssertEqual(try app.loadEntries().map(\.host), ["after.example.com"])
    }

    /// The store has read nothing yet, and the files are those of an earlier version.
    func testAnOutcomeSubmittedBeforeAClearStaysErasedWhileTheMarkerIsMigrated() throws {
        try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode([entry("legacy.example.com", nil, at: 10)]).write(to: fileURL)
        let queue = DispatchQueue(label: "PluginExecutionDiagnosticsStallTests")
        queue.suspend()
        let tunnel = PluginExecutionDiagnosticsStore(fileURL: fileURL, flushDelay: 60, queue: queue)
        let app = PluginExecutionDiagnosticsStore(fileURL: fileURL, flushDelay: 60).warmed()
        tunnel.record(subject("before.example.com"), .executed)
        let cleared = Result { try app.clear() }
        tunnel.record(subject("after.example.com"), .executed)
        queue.resume()
        try cleared.get()

        tunnel.flush()

        XCTAssertEqual(try app.loadEntries().map(\.host), ["after.example.com"])
    }

    /// Only the published file is left to tell when the clear was.
    func testAQueuedOutcomeStaysErasedWhenTheMarkerIsLostAfterTheClear() throws {
        let queue = DispatchQueue(label: "PluginExecutionDiagnosticsStallTests")
        queue.suspend()
        let tunnel = PluginExecutionDiagnosticsStore(fileURL: fileURL, flushDelay: 60, queue: queue)
        let app = PluginExecutionDiagnosticsStore(fileURL: fileURL, flushDelay: 60).warmed()
        tunnel.record(subject("before.example.com"), .executed)
        let cleared = Result {
            try app.clear()
            try FileManager.default.removeItem(at: PluginExecutionDiagnosticsStore.markerURL(of: fileURL))
        }
        queue.resume()
        try cleared.get()

        tunnel.flush()

        XCTAssertEqual(try app.loadEntries(), [])
    }

    func testABurstWhileTheStorageStallsIsBoundedAndDrainsOnceItResumes() throws {
        let store = PluginExecutionDiagnosticsStore(fileURL: fileURL, flushDelay: 60).warmed()
        store.waitForBufferedRecords()
        let isStalled = OSAllocatedUnfairLock(initialState: true)
        let entered = DispatchSemaphore(value: 0)
        let resumed = DispatchSemaphore(value: 0)
        store.willReadClear.withLock {
            $0 = {
                guard isStalled.withLock({ $0 }) else { return }
                entered.signal()
                _ = resumed.wait(timeout: .now() + 5)
            }
        }
        let started = ContinuousClock.now

        store.record(subject("h0.example.com"), .executed)
        XCTAssertEqual(entered.wait(timeout: .now() + 5), .success)
        for index in 1 ..< 500 {
            store.record(subject("h\(index).example.com"), .executed)
        }

        XCTAssertLessThan(ContinuousClock.now - started, .seconds(2))
        XCTAssertEqual(store.pendingSubmissionCount, PluginDiagnosticsIngress.capacity)
        isStalled.withLock { $0 = false }
        resumed.signal()
        store.flush()

        XCTAssertEqual(store.pendingSubmissionCount, 0)
        try XCTAssertEqual(
            Set(store.loadEntries().map(\.host)),
            Set((0 ..< PluginDiagnosticsIngress.capacity).map { "h\($0).example.com" }),
            "what overflowed is dropped",
        )
        store.record(subject("later.example.com"), .executed)
        XCTAssertTrue(store.entries().contains { $0.host == "later.example.com" }, "accepted again")
    }

    /// The writer has read nothing yet, and both files that told of the clear are gone by the time it does.
    func testAnOutcomeFromBeforeAClearStaysErasedWhenBothFilesAreGoneBeforeAColdWriterReadsThem() throws {
        for isReestablishedByAnother in [false, true] {
            try? FileManager.default.removeItem(at: fileURL.deletingLastPathComponent())
            let queue = DispatchQueue(label: "PluginExecutionDiagnosticsStallTests")
            queue.suspend()
            let tunnel = PluginExecutionDiagnosticsStore(fileURL: fileURL, flushDelay: 60, queue: queue)
            let app = PluginExecutionDiagnosticsStore(fileURL: fileURL, flushDelay: 60).warmed()
            tunnel.record(subject("before.example.com"), .executed)
            let lost = Result {
                try app.clear()
                try FileManager.default.removeItem(at: PluginExecutionDiagnosticsStore.markerURL(of: fileURL))
                try FileManager.default.removeItem(at: fileURL)
                if isReestablishedByAnother {
                    PluginExecutionDiagnosticsStore(fileURL: fileURL, flushDelay: 60).waitForBufferedRecords()
                }
            }
            queue.resume()
            try lost.get()

            tunnel.flush()

            XCTAssertEqual(try app.loadEntries(), [], "\(isReestablishedByAnother)")
            tunnel.record(subject("after.example.com"), .executed)
            tunnel.flush()
            XCTAssertEqual(try app.loadEntries().map(\.host), ["after.example.com"], "\(isReestablishedByAnother)")
        }
    }
}
